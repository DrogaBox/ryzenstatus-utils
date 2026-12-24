// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AudioToolbox
import Foundation

/// The volume given to monitors and TVs that have none of their own. No tap is
/// ever made here: a fake path stands in for the audio system.
enum SoftwareOutputVolumeTests {
    static func run(_ suite: TestSuite) {
        level(suite)
        ramp(suite)
        claims(suite)
        claimsInOrder(suite)
        claimsOnceHeard(suite)
        ownSounds(suite)
        rest(suite)
        lowering(suite)
        permission(suite)
        failure(suite)
        comingAndGoing(suite)
        stopping(suite)
        strings(suite)
    }

    // MARK: - Level

    private static func level(_ suite: TestSuite) {
        typealias Level = SoftwareOutputLevel
        suite.expect(Level(saved: nil, muted: false) == .untouched && Level.untouched.isUntouched
                        && Level.untouched.gain == 1,
                     "an output nobody moved shows the full level it is heard at")
        for broken in [Double.nan, .infinity, -0.2, 1.5] {
            suite.expect(Level(saved: broken, muted: false).volume == Level.safeVolume,
                         "a saved level of \(broken) starts low, never at the top")
        }
        suite.expect(Level(saved: "loud", muted: false).volume == Level.safeVolume, "and so does one that is not a number")
        suite.expect(Level.safeVolume > 0 && Level.safeVolume <= 0.3, "the safe level is audible and low")
        suite.expect(Level(saved: 0.5, muted: false).volume == 0.5 && Level(saved: 0.0, muted: true).muted,
                     "a good saved level is kept")

        suite.expectClose(Double(Level(volume: 0.5, muted: false).gain), 0.25, "half way sounds as it does for an app")
        suite.expect(Level(volume: 0.5, muted: true).gain == 0 && Level(volume: 1, muted: true).gain == 0,
                     "muted is silence at every level")
        suite.expect(!Level(volume: 1, muted: true).isUntouched, "muted at the top still has work to do")
        suite.expect(Level(volume: 0.004, muted: false).gain == 0, "what is shown as 0% is silent")

        let half = Level(volume: 0.5, muted: false)
        suite.expect(half.setting(volume: 0, muted: nil) == Level(volume: 0, muted: true), "the bottom of the slider mutes")
        suite.expect(Level(volume: 0.5, muted: true).setting(volume: 0.6, muted: nil) == Level(volume: 0.6, muted: false),
                     "a new level unmutes")
        suite.expect(half.setting(volume: nil, muted: true) == Level(volume: 0.5, muted: true)
                        && Level(volume: 0.5, muted: true).setting(volume: nil, muted: false) == half,
                     "mute keeps the level it goes back to")
        suite.expect(half.setting(volume: 7, muted: nil) == .untouched && half.setting(volume: -7, muted: nil).volume == 0,
                     "no level is out of range")
    }

    // MARK: - Ramp

    private static let block = 0.01
    private static func time(_ seconds: Double) -> UInt64 { AudioConvertNanosToHostTime(UInt64(seconds * 1_000_000_000)) }

    private static func ramp(_ suite: TestSuite) {
        let ramp = SoftwareOutputRamp()
        var now = 100.0
        func next(_ target: Float) -> Float {
            now += block
            return ramp.next(toward: target, hostTime: time(now))
        }
        ramp.resume()
        suite.expect(next(1) == 0, "the first block ever starts from silence, whatever the level")
        var last: Float = 0
        var steepest: Float = 0
        var blocks = 0
        while last < 1, blocks < 1000 {
            let value = next(1)
            steepest = max(steepest, value - last)
            last = value
            blocks += 1
        }
        suite.expectClose(Double(blocks) * block, SoftwareOutputRamp.secondsToFull,
                          "full level takes the whole rise", tol: 0.021)
        suite.expect(steepest < 0.05, "and no block jumps")
        suite.expect(next(0.2) == 0.2, "a drop is taken at once")
        suite.expect(next(0) == 0, "mute too")
        suite.expect(next(1) < 0.05, "and unmuting rises again")
        ramp.resume()
        suite.expect(next(0.5) == 0.5, "after a silence the sound starts at its level, with nothing cut off")
        suite.expect(next(0.9) < 0.6, "and a later rise is slow again")
        ramp.reset()
        suite.expect(next(0.5) < 0.05, "after a break in a sound the level rises from silence")
        let before = next(0.5)
        suite.expect(next(.nan) == before, "a level that is not a number changes nothing")
    }

    // MARK: - Who plays whom

    private static func claims(_ suite: TestSuite) {
        let claims = SoftwareOutputClaims()
        var order: [String] = []
        let follower = NSObject()
        suite.expect(claims.release([1]) { order.append("alone") }.wait(timeout: .now()) == .success && order == ["alone"],
                     "with no output lowered an app is handed back right away, on the same thread")

        claims.claim([7, 3])
        suite.expect(claims.current == [3, 7], "an app its own engine plays is left out")
        var told: [[AudioObjectID]] = []
        claims.follow(follower, since: [3, 7]) { told.append($0); order.append("told") }
        suite.expect(told.isEmpty, "an output that started with the right list is told nothing")
        claims.claim([3])
        suite.expect(told.isEmpty, "an app two engines play changes nothing for the output")
        claims.setProcessors([90])
        claims.setProcessors([90])
        suite.expect(told == [[3, 7, 90]], "an equaliser that plays the whole system is left out, and told once")

        order = []
        suite.expect(claims.release([7]) { order.append("handed back") }.wait(timeout: .now() + 5) == .success
                        && order == ["told", "handed back"] && told.last == [3, 90],
                     "the output takes the app back before its own engine lets go")
        _ = claims.release([3]) {}.wait(timeout: .now() + 5)
        suite.expect(told.last == [3, 90], "one of two engines letting go is not enough")
        _ = claims.release([3]) {}.wait(timeout: .now() + 5)
        suite.expect(told.last == [90], "the last one is")
        claims.unfollow(follower)
        let count = told.count
        claims.claim([5])
        suite.expect(told.count == count, "an output that is gone hears nothing more")
        suite.expect(SoftwareOutputLevels.box(for: "test.a") === SoftwareOutputLevels.box(for: "test.a")
                        && SoftwareOutputLevels.box(for: "test.a") !== SoftwareOutputLevels.box(for: "test.b")
                        && SoftwareOutputLevels.box(for: "test.b").value == 1,
                     "each output keeps one level box, at full until something is lowered")
    }

    /// An app handed back while an output starts must not be left out again.
    private static func claimsInOrder(_ suite: TestSuite) {
        let claims = SoftwareOutputClaims()
        let follower = NSObject()
        claims.claim([1, 2])
        var told: [[AudioObjectID]] = []
        let done = DispatchSemaphore(value: 0)
        claims.follow(follower, since: [1]) { list in
            if told.isEmpty {
                // The change comes in the middle of telling the first list.
                DispatchQueue.global().async { claims.setProcessors([90]); done.signal() }
                usleep(50_000)
            }
            told.append(list)
        }
        suite.expect(done.wait(timeout: .now() + 5) == .success && told == [[1, 2], [1, 2, 90]],
                     "an output with an old list is told the new one, and the newest always comes last")
    }

    private static func claimsOnceHeard(_ suite: TestSuite) {
        let claims = SoftwareOutputClaims()
        let follower = NSObject()
        var looks = 0
        claims.claim([1], once: { looks += 1; return false })
        suite.expect(looks == 0 && claims.current == [1], "with no output lowered nothing is waited for")

        var toldAt: Int?
        claims.follow(follower, since: [1]) { _ in toldAt = looks }
        claims.claim([2], once: { looks += 1; return looks == 3 })
        suite.expect(toldAt == 3 && claims.current == [1, 2],
                     "an app that is playing is left out only once its own engine is heard")
        let started = ProcessInfo.processInfo.systemUptime
        claims.claim([3], once: { false })
        let waited = ProcessInfo.processInfo.systemUptime - started
        suite.expect(claims.current == [1, 2, 3] && waited >= SoftwareOutputClaims.firstBlockLimit && waited < 10,
                     "an engine that never plays is not waited for without end")
    }

    // MARK: - This app's own sounds

    /// A sound that is only told to play.
    private final class SilentSound: OwnSound {
        var plays = 0
        var volume: Float = 1
        var isPlaying = false
        func play() -> Bool { plays += 1; isPlaying = true; return true }
    }

    private static func ownSounds(_ suite: TestSuite) {
        let before = SoftwareOutputLevels.ownSounds
        defer { SoftwareOutputLevels.ownSounds = before }
        SoftwareOutputLevels.ownSounds = 0.5

        var clock = 100.0
        var steps: [[Double]] = []
        var alarm: NotchMascotAlarmRise? = NotchMascotAlarmRise(now: { clock }) { volume, goal, rest in
            steps.append([Double(volume), Double(goal), rest])
        }
        func last(_ expected: [Double]) -> Bool {
            zip(steps.last ?? [], expected).allSatisfy { abs($0 - $1) < 0.0001 }
        }
        suite.expect(steps.count == 1 && last([0.09, 0.5, 30]), "an alarm starts soft and rises to the level of the output")
        clock += 15
        SoftwareOutputLevels.ownSounds = 0
        suite.expect(steps.count == 2 && last([0, 0, 15]), "muting the output silences an alarm that is ringing")
        clock += 5
        SoftwareOutputLevels.ownSounds = 0.1
        suite.expect(steps.count == 3 && last([0.0726667, 0.1, 10]), "and it is heard again, as far up as it would have been")
        clock += 60
        SoftwareOutputLevels.ownSounds = 0.2
        suite.expect(steps.count == 4 && last([0.2, 0.2, 0]), "one that is at the top goes straight to the new level")
        SoftwareOutputLevels.ownSounds = 0.2
        alarm = nil
        SoftwareOutputLevels.ownSounds = 0.3
        suite.expect(steps.count == 4 && alarm == nil, "a level that stays and an alarm that stopped change nothing")

        let sound = SilentSound()
        sound.ringAtOutputLevel()
        SoftwareOutputLevels.ownSounds = 0
        sound.ringAtOutputLevel()
        suite.expect(sound.plays == 1 && sound.volume == 0, "a timer's sound in the middle of a ring takes the new level too")
        sound.isPlaying = false
        sound.ringAtOutputLevel()
        suite.expect(sound.plays == 2, "and rings again once it ended")
    }

    // MARK: - The controller

    private final class FakePath: SoftwareOutputPath {
        let uid: String
        var gain: Float { didSet { gains.append(gain) } }
        var gains: [Float] = []
        var callbacks: UInt64 = 0
        var isWaiting = true
        var requiresRebuild = false
        var rests = 0
        var failsToRest = false
        var stopped = false
        init(uid: String, gain: Float) {
            self.uid = uid
            self.gain = gain
        }
        func rest(onFailure: @escaping () -> Void) {
            rests += 1
            isWaiting = true
            if failsToRest { onFailure() }
        }
        func stop() { stopped = true }
    }

    private final class Rig {
        let defaults: UserDefaults
        var volume: SoftwareOutputVolume!
        var now = 1000.0
        var permission = SoftwareOutputVolume.Permission.granted
        var asked = 0
        var answer: ((Bool) -> Void)?
        var pending: [(uid: String, gain: Float, done: ((any SoftwareOutputPath)?) -> Void)] = []
        var paths: [FakePath] = []
        var later: [(delay: Double, run: () -> Void)] = []
        var changes = 0

        init(_ name: String, levels: [String: Any] = [:], muted: [String] = []) {
            defaults = ScratchDefaults.make("software-output-\(name)")
            if !levels.isEmpty { defaults.set(levels, forKey: DefaultsKey.softwareOutputLevels) }
            if !muted.isEmpty { defaults.set(muted, forKey: DefaultsKey.softwareOutputsMuted) }
            volume = start()
        }

        func start() -> SoftwareOutputVolume {
            let volume = SoftwareOutputVolume(defaults: defaults, environment: .init(
                build: { [unowned self] in pending.append(($0, $1, $2)) },
                permission: { [unowned self] in permission },
                askPermission: { [unowned self] in asked += 1; answer = $0 },
                now: { [unowned self] in now },
                after: { [unowned self] in later.append(($0, $1)) }))
            volume.onChange = { [unowned self] in changes += 1; _ = self.volume?.check() }
            return volume
        }

        /// Answers the build asked for first.
        @discardableResult
        func land(_ works: Bool = true) -> FakePath? {
            guard !pending.isEmpty else { return nil }
            let build = pending.removeFirst()
            guard works else { build.done(nil); return nil }
            let path = FakePath(uid: build.uid, gain: build.gain)
            paths.append(path)
            build.done(path)
            return path
        }
    }

    private static func box(_ uid: String) -> Float { SoftwareOutputLevels.box(for: uid).value }

    private static func rest(_ suite: TestSuite) {
        let rig = Rig("rest")
        suite.expect(rig.volume.update(present: ["tv.rest"], playing: []) == nil && rig.pending.isEmpty
                        && rig.volume.active.isEmpty && rig.asked == 0,
                     "an output at full level has nothing built, nothing asked and no timer")
        suite.expect(rig.volume.level(of: "tv.rest") == .untouched && box("tv.rest") == 1, "and is played as it was")
        suite.expect(rig.volume.set(volume: 1, muted: nil, of: "tv.rest") == nil && rig.pending.isEmpty,
                     "moving the slider to where it already is builds nothing")
        suite.expect(rig.defaults.object(forKey: DefaultsKey.softwareOutputLevels) == nil
                        && rig.defaults.object(forKey: DefaultsKey.softwareOutputsMuted) == nil,
                     "nor does it leave anything saved")
        suite.expect(rig.volume.set(volume: 0.5, muted: nil, of: "tv.gone") == nil && rig.pending.isEmpty,
                     "an output that is not connected gets nothing built")
    }

    private static func lowering(_ suite: TestSuite) {
        let uid = "tv.lower"
        let rig = Rig("lower")
        _ = rig.volume.update(present: [uid], playing: [])
        _ = rig.volume.set(volume: 0.5, muted: nil, of: uid)
        suite.expect(rig.pending.map(\.uid) == [uid] && rig.pending.first?.gain == 0.25, "the first step down builds its path")
        suite.expect(box(uid) == 0.25, "and lowers the apps that have an engine of their own")
        _ = rig.volume.set(volume: 0.25, muted: nil, of: uid)
        suite.expect(rig.pending.count == 1, "a slider still moving does not build a second one")
        let path = rig.land()
        suite.expect(path?.gain == 0.0625 && rig.volume.active == [uid] && rig.changes == 1,
                     "the path starts where the slider is by then, not where it was")
        suite.expect((rig.defaults.dictionary(forKey: DefaultsKey.softwareOutputLevels)?[uid] as? Double) == 0.25,
                     "the level is kept for the next time")

        _ = rig.volume.set(volume: nil, muted: true, of: uid)
        suite.expect(path?.gain == 0 && rig.volume.level(of: uid) == SoftwareOutputLevel(volume: 0.25, muted: true)
                        && rig.defaults.stringArray(forKey: DefaultsKey.softwareOutputsMuted) == [uid],
                     "mute silences it and is remembered")
        _ = rig.volume.set(volume: nil, muted: false, of: uid)
        suite.expect(path?.gain == 0.0625 && rig.defaults.object(forKey: DefaultsKey.softwareOutputsMuted) == nil,
                     "unmuting goes back to the same level")

        // Through the top and back.
        suite.expect(rig.volume.set(volume: 1, muted: nil, of: uid) == SoftwareOutputVolume.untouchedWindow
                        && path?.gain == 1 && path?.stopped == false,
                     "at the top the path stays a moment")
        rig.now += 1
        suite.expect(rig.volume.check() == SoftwareOutputVolume.untouchedWindow - 1, "for as long as it said")
        _ = rig.volume.set(volume: 0.9, muted: nil, of: uid)
        rig.now += 1.5
        _ = rig.volume.set(volume: 1, muted: nil, of: uid)
        suite.expect(path?.stopped == false && rig.pending.isEmpty, "a slider dragged through the top keeps it")
        rig.now += SoftwareOutputVolume.untouchedWindow
        suite.expect(rig.volume.check() == nil && path?.stopped == true && rig.volume.active.isEmpty,
                     "then it goes, and the output costs nothing again")
        suite.expect(rig.defaults.object(forKey: DefaultsKey.softwareOutputLevels) == nil, "with nothing left saved")

        // A saved level is there from the first look, before anything plays.
        let next = Rig("lower-next", levels: [uid: 0.5, "tv.broken": Double.nan])
        _ = next.volume.update(present: [uid], playing: [])
        suite.expect(next.pending.first?.gain == 0.25 && next.volume.level(of: uid).volume == 0.5,
                     "the next start brings the level back by itself")
        suite.expect(next.volume.level(of: "tv.broken").volume == SoftwareOutputLevel.safeVolume,
                     "and a spoiled one starts low")

        // Nothing to play: the path is put back to waiting.
        let quiet = next.land()
        quiet?.isWaiting = false
        suite.expect(next.volume.update(present: [uid], playing: []) == MixerRoutingSupport.engineSilenceWindow
                        && quiet?.rests == 0, "a path that went quiet is timed")
        next.now += MixerRoutingSupport.engineSilenceWindow
        suite.expect(next.volume.check() == nil && quiet?.rests == 1, "and stops running after the silence")
        suite.expect(next.volume.check() == nil && quiet?.rests == 1, "a path that waits asks for no timer")
    }

    private static func permission(_ suite: TestSuite) {
        let uid = "tv.permission"
        let rig = Rig("permission")
        rig.permission = .denied
        _ = rig.volume.update(present: [uid], playing: [])
        suite.expect(!rig.volume.lacksPermission, "nothing is said about a permission nobody needed")
        _ = rig.volume.set(volume: 0.3, muted: nil, of: uid)
        suite.expect(rig.pending.isEmpty && rig.volume.lacksPermission && rig.asked == 0,
                     "without the permission nothing is tapped: it would only make the Mac silent")
        suite.expect(rig.volume.level(of: uid) == .untouched && box(uid) == 1,
                     "and the slider says what is heard, full level")
        suite.expect(rig.volume.check() == nil && rig.pending.isEmpty, "nothing is tried again by itself")
        rig.permission = .granted
        _ = rig.volume.set(volume: 0.3, muted: nil, of: uid)
        suite.expect(rig.pending.count == 1 && !rig.volume.lacksPermission, "the next move of the slider does")

        let asks = Rig("permission-ask")
        asks.permission = .unknown
        _ = asks.volume.update(present: [uid], playing: [])
        suite.expect(asks.asked == 0, "macOS asks nothing until a level is lowered")
        _ = asks.volume.set(volume: 0.5, muted: nil, of: uid)
        _ = asks.volume.set(volume: 0.4, muted: nil, of: uid)
        suite.expect(asks.asked == 1 && asks.pending.isEmpty, "then it asks once, and nothing is tapped before the answer")
        asks.answer?(true)
        suite.expect(asks.pending.count == 1 && asks.pending.first?.gain == 0.16, "yes builds the path at the latest level")

        let refuses = Rig("permission-refuse")
        refuses.permission = .unknown
        _ = refuses.volume.update(present: [uid], playing: [])
        _ = refuses.volume.set(volume: 0.5, muted: nil, of: uid)
        refuses.answer?(false)
        suite.expect(refuses.pending.isEmpty && refuses.volume.lacksPermission && refuses.volume.level(of: uid) == .untouched,
                     "no leaves the output as it was, and shows it so")
        suite.expect(refuses.volume.check() == nil && refuses.asked == 1, "without asking again")
    }

    private static func failure(_ suite: TestSuite) {
        let uid = "tv.failure"
        let rig = Rig("failure")
        _ = rig.volume.update(present: [uid], playing: [uid])
        _ = rig.volume.set(volume: 0.5, muted: nil, of: uid)
        var tries = 0
        while !rig.pending.isEmpty, tries < 20 {
            tries += 1
            rig.land(false)
            suite.expect(rig.pending.isEmpty, "a path that failed is not tried again in the same breath")
            rig.now += rig.volume.check() ?? 0
            _ = rig.volume.check()
        }
        suite.expect(tries == SoftwareOutputVolume.attempts && rig.volume.level(of: uid) == .untouched && box(uid) == 1,
                     "after a few tries the output shows the full level it is heard at")

        // A path that stops being played.
        _ = rig.volume.set(volume: 0.5, muted: nil, of: uid)
        let path = rig.land()!
        path.isWaiting = false
        let window = MixerRoutingSupport.engineRenderStallWindow
        for _ in 0..<5 {
            path.callbacks += 100
            suite.expect(rig.volume.update(present: [uid], playing: [uid]) == window, "a path that plays is looked at now and then")
            rig.now += window
        }
        suite.expect(rig.pending.isEmpty, "and left alone")
        // Each new one plays a block and stalls again.
        var last = path
        for attempt in 1...SoftwareOutputVolume.attempts {
            last.callbacks += 1
            _ = rig.volume.update(present: [uid], playing: [uid])
            rig.now += window
            let delay = rig.volume.check()
            guard attempt < SoftwareOutputVolume.attempts else { break }
            suite.expect(delay != nil && rig.pending.isEmpty && !last.stopped, "one that stalls is replaced after a pause")
            rig.now += delay ?? 0
            _ = rig.volume.check()
            suite.expect(rig.pending.count == 1 && last.gain == 0 && !last.stopped,
                         "it is silenced first, and stays until the new one is there")
            let old = last
            last = rig.land()!
            last.isWaiting = false
            suite.expect(old.stopped && last.gain == 0.25, "then the new one takes over at the level")
        }
        suite.expect(!last.stopped && last.gain == 0 && rig.volume.level(of: uid) == SoftwareOutputLevel(volume: 0.5, muted: true)
                        && box(uid) == 0,
                     "when nothing helps the output stays silent and shows as muted, never at full level")
        suite.expect(rig.volume.check() == nil && rig.pending.isEmpty, "with no timer left running")
        suite.expect((rig.defaults.dictionary(forKey: DefaultsKey.softwareOutputLevels)?[uid] as? Double) == 0.5
                        && rig.defaults.object(forKey: DefaultsKey.softwareOutputsMuted) == nil,
                     "that mute is not one the person chose, so it is not saved")
        _ = rig.volume.set(volume: nil, muted: false, of: uid)
        suite.expect(rig.volume.level(of: uid) == SoftwareOutputLevel(volume: 0.5, muted: false), "unmuting tries again at the level it had")

        // A path that lasted has its tries back.
        let lasting = Rig("failure-lasting", levels: [uid: 0.5])
        _ = lasting.volume.update(present: [uid], playing: [uid])
        for _ in 0..<(SoftwareOutputVolume.attempts * 2) {
            let path = lasting.land()!
            path.isWaiting = false
            for _ in 0..<4 {
                path.callbacks += 100
                lasting.now += window
                _ = lasting.volume.check()
            }
            lasting.now += window
            lasting.now += lasting.volume.check() ?? 0
            _ = lasting.volume.check()
        }
        suite.expect(lasting.pending.count == 1 && !lasting.volume.level(of: uid).muted,
                     "one stall now and then is always put right")

        // The output changed under the path.
        let format = Rig("failure-format", levels: [uid: 0.5])
        _ = format.volume.update(present: [uid], playing: [])
        let first = format.land()!
        first.requiresRebuild = true
        _ = format.volume.check()
        suite.expect(format.pending.count == 1 && first.gain == 0 && !first.stopped, "a new format builds a new path")
        suite.expect(format.land()?.gain == 0.25 && first.stopped, "which takes over at the same level")
    }

    private static func comingAndGoing(_ suite: TestSuite) {
        let (tv, monitor) = ("tv.moves", "monitor.moves")
        let rig = Rig("moves", levels: [tv: 0.5, monitor: 0.7])
        _ = rig.volume.update(present: [tv, monitor], playing: [])
        suite.expect(Set(rig.pending.map(\.uid)) == [tv, monitor],
                     "every connected output below full is ready before it is chosen")
        let paths = [rig.land()!, rig.land()!]
        let path = paths.first { $0.uid == tv }!
        _ = rig.volume.set(volume: 0.2, muted: nil, of: monitor)
        suite.expect(path.gain == 0.25 && rig.volume.level(of: tv).volume == 0.5, "each keeps its own level")

        _ = rig.volume.update(present: [monitor], playing: [])
        suite.expect(!path.stopped && rig.pending.isEmpty, "a monitor that sleeps keeps its path, so it cannot come back loud")
        _ = rig.volume.update(present: [tv, monitor], playing: [tv])
        suite.expect(rig.pending.map(\.uid) == [tv] && path.gain == 0 && !path.stopped,
                     "when it returns the path is replaced, silent in between")
        let returned = rig.land()!
        suite.expect(path.stopped && returned.gain == 0.25, "and the level is the one it had")

        // Sleep.
        returned.isWaiting = true
        let rests = returned.rests
        rig.volume.woke()
        suite.expect(returned.rests == rests + 1, "after a sleep a waiting path is started again")
        returned.isWaiting = false
        rig.volume.woke()
        suite.expect(returned.rests == rests + 1, "and one that plays is watched instead")

        // A replacement still being built when the level goes to the top.
        let late = Rig("moves-late", levels: [tv: 0.5])
        _ = late.volume.update(present: [tv], playing: [])
        let replaced = late.land()!
        replaced.requiresRebuild = true
        _ = late.volume.check()
        _ = late.volume.set(volume: 1, muted: nil, of: tv)
        late.now += SoftwareOutputVolume.untouchedWindow
        _ = late.volume.check()
        _ = late.volume.set(volume: 0.5, muted: nil, of: tv)
        suite.expect(replaced.stopped && late.pending.count == 2, "lowering it again builds another one")
        suite.expect(late.land()?.stopped == true && late.volume.active.isEmpty, "the first one lands too late and is let go")
        suite.expect(late.land()?.stopped == false && late.volume.active == [tv], "the other one plays")

        // An output given up on is tried again when it comes back.
        let lost = Rig("moves-lost", levels: [tv: 0.5])
        _ = lost.volume.update(present: [tv], playing: [])
        for _ in 0..<SoftwareOutputVolume.attempts {
            lost.land(false)
            lost.now += 100
            _ = lost.volume.check()
        }
        suite.expect(lost.pending.isEmpty && lost.volume.level(of: tv) == .untouched, "given up")
        _ = lost.volume.update(present: [], playing: [])
        _ = lost.volume.update(present: [tv], playing: [])
        suite.expect(lost.pending.count == 1 && lost.volume.level(of: tv).volume == 0.5 && box(tv) == 0.25,
                     "a return is a new chance, at the level that was chosen")
    }

    private static func stopping(_ suite: TestSuite) {
        let uid = "tv.stop"
        let rig = Rig("stop", levels: [uid: 0.5])
        _ = rig.volume.update(present: [uid], playing: [])
        let path = rig.land()!
        rig.volume.stop(fading: true)
        suite.expect(path.gain == 1 && !path.stopped && box(uid) == 1, "switched off, the level rises first")
        suite.expect((rig.later.first?.delay ?? 0) > SoftwareOutputRamp.secondsToFull, "for the whole of the rise")
        rig.later.first?.run()
        suite.expect(path.stopped && rig.volume.active.isEmpty, "and then the path goes")
        suite.expect((rig.defaults.dictionary(forKey: DefaultsKey.softwareOutputLevels)?[uid] as? Double) == 0.5,
                     "the level is there for when it is switched on again")

        rig.volume = rig.start()
        _ = rig.volume.update(present: [uid], playing: [])
        rig.volume.stop()
        let late = rig.land()!
        suite.expect(late.stopped && rig.volume.active.isEmpty, "a path that lands after that is let go")
    }

    private static func strings(_ suite: TestSuite) {
        let english = SoftwareVolumeStrings.localized(.enUS)
        for language in AppLanguage.allCases {
            let strings = SoftwareVolumeStrings.localized(language)
            suite.expect(strings.toggle.contains("HDMI") && strings.toggle.contains("DisplayPort")
                            && strings.caption.contains("macOS") && strings.caption.contains("RyzenStatus")
                            && (language == .enUS || strings.caption != english.caption),
                         "\(language.rawValue): the option says what it does and what happens on quitting")
        }
        let keys = [DefaultsKey.softwareOutputVolumeEnabled, DefaultsKey.softwareOutputLevels, DefaultsKey.softwareOutputsMuted]
        suite.expect(Set(keys).isSubset(of: SettingsBackupSupport.exportKeys()), "a backup carries the levels")
    }
}
