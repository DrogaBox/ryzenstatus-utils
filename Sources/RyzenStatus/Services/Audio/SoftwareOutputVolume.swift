// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import AudioToolbox
import Foundation

/// The level this app gives an output that has no volume of its own, which is
/// how macOS leaves the sound of a monitor or a TV on HDMI or DisplayPort: at
/// full level, with the volume keys doing nothing.
struct SoftwareOutputLevel: Equatable {
    /// Full level and not muted: what macOS plays without this app.
    static let untouched = SoftwareOutputLevel(volume: 1, muted: false)
    /// Where an output starts when its saved level makes no sense: audible,
    /// and never loud.
    static let safeVolume = 0.25

    let volume: Double
    let muted: Bool

    init(volume: Double, muted: Bool) {
        self.volume = volume.isFinite ? min(max(volume, 0), 1) : Self.safeVolume
        self.muted = muted
    }

    /// An output nobody has moved yet plays at full level already, so that is
    /// what its slider says.
    init(saved: Any?, muted: Bool) {
        guard let saved else {
            self.init(volume: 1, muted: muted)
            return
        }
        let volume = (saved as? NSNumber)?.doubleValue ?? .nan
        self.init(volume: (0...1).contains(volume) ? volume : Self.safeVolume, muted: muted)
    }

    var isUntouched: Bool { !muted && MixerRoutingSupport.isUnity(volume) }

    /// The app sliders' curve, so a position sounds the same everywhere.
    var gain: Float {
        if isUntouched { return 1 }
        return muted || MixerRoutingSupport.mutesOutput(atVolume: volume) ? 0
            : MixerRoutingSupport.gain(forVolume: volume)
    }

    /// The slider and the keys, by the rules every other output follows: a new
    /// level also throws the mute switch at the bottom and releases it above.
    func setting(volume: Double?, muted: Bool?) -> SoftwareOutputLevel {
        let next = SoftwareOutputLevel(volume: volume ?? self.volume, muted: self.muted)
        let mutes = muted ?? (volume == nil ? self.muted : MixerRoutingSupport.mutesOutput(atVolume: next.volume))
        return SoftwareOutputLevel(volume: next.volume, muted: mutes)
    }
}

/// How fast the level of an output may rise. A drop is taken at once; a rise
/// from silence to full takes a third of a second, however the slider jumped.
/// Touched only by one IO proc.
final class SoftwareOutputRamp {
    static let secondsToFull = 0.3
    private var applied: Float = 0
    private var resumes = false
    private var lastHostTime: UInt64?

    func next(toward target: Float, hostTime: UInt64) -> Float {
        let elapsed = lastHostTime.map { hostTime > $0 ? hostTime - $0 : 0 } ?? 0
        lastHostTime = hostTime
        guard target.isFinite else { return applied }
        if resumes || target <= applied {
            applied = target
        } else {
            let seconds = Double(AudioConvertHostTimeToNanos(elapsed)) / 1_000_000_000
            applied = min(target, applied + Float(seconds / Self.secondsToFull))
        }
        resumes = false
        return applied
    }

    /// The next block follows a silence, and starts where the slider is: a
    /// fade there would only take the beginning off the sound. The first one
    /// ever can land in the middle of a sound, and still rises from silence.
    func resume() { resumes = lastHostTime != nil }

    /// The next block follows a break in something that was playing.
    func reset() { applied = 0 }
}

/// The level of each output as the audio threads read it, 1 where nothing is
/// lowered. One box for each output for as long as the app runs, so an engine
/// can keep the one it started with.
enum SoftwareOutputLevels {
    private static let lock = NSLock()
    private static var boxes: [String: AtomicFloatBox] = [:]
    private static let own = AtomicFloatBox(1)

    static func box(for uid: String) -> AtomicFloatBox {
        lock.withLock {
            if let box = boxes[uid] { return box }
            let box = AtomicFloatBox(1)
            boxes[uid] = box
            return box
        }
    }

    /// The level of the output in use, for the sounds this app makes itself.
    /// They cannot go through the tap that lowers everybody else's. Set on
    /// the main thread, with `ownSoundsDidChange` for what is already playing.
    static var ownSounds: Float {
        get { own.value }
        set {
            guard newValue != own.value else { return }
            own.value = newValue
            NotificationCenter.default.post(name: ownSoundsDidChange, object: nil)
        }
    }
    static let ownSoundsDidChange = Notification.Name("SoftwareOutputLevels.ownSoundsDidChange")
}

/// What the app needs of a sound of its own.
protocol OwnSound: AnyObject {
    var volume: Float { get set }
    var isPlaying: Bool { get }
    @discardableResult func play() -> Bool
}

extension NSSound: OwnSound {}

extension OwnSound {
    /// Plays at the level of an output whose volume this app makes, and as
    /// always on every other.
    @discardableResult
    func playAtOutputLevel() -> Bool {
        volume = SoftwareOutputLevels.ownSounds
        return play()
    }

    /// One more ring of a sound that can still be in the last one. That one
    /// goes on, at the level of now.
    func ringAtOutputLevel() {
        volume = SoftwareOutputLevels.ownSounds
        if !isPlaying { play() }
    }
}

/// The audio processes that the engine of an output must leave alone, because
/// this app already plays them through an engine of their own, or because they
/// play what other apps handed them.
///
/// The order matters. An app left to its own engine too early, or handed back
/// too late, would be heard at full level for a moment; heard twice at the
/// lowered level is the lesser evil. So an app's engine claims it once it
/// plays, and gives it back before it stops.
final class SoftwareOutputClaims {
    static let shared = SoftwareOutputClaims()

    /// Held while the engines are told, so two changes cannot reach a tap in
    /// the wrong order.
    private let delivery = NSLock()
    private let lock = NSLock()
    private var counts: [AudioObjectID: Int] = [:]
    private var processors: Set<AudioObjectID> = []
    private var followers: [ObjectIdentifier: ([AudioObjectID]) -> Void] = [:]
    private let queue = DispatchQueue(label: "com.ryzenstatus.utils.mixer.claims", qos: .userInitiated)

    /// How long a new engine is waited for before it gets its app anyway.
    static let firstBlockLimit = 0.5

    /// Any thread but the main one. `isHeard` tells whether the app's own
    /// engine has played its first block. Until then its tap mutes nothing,
    /// and an app left out by then would be heard at full level. With no
    /// output to tell nothing is waited for.
    func claim(_ objects: [AudioObjectID], once isHeard: () -> Bool = { true }) {
        let limit = ProcessInfo.processInfo.systemUptime + Self.firstBlockLimit
        while lock.withLock({ !followers.isEmpty }), !isHeard(), ProcessInfo.processInfo.systemUptime < limit {
            usleep(5_000)
        }
        change { objects.forEach { counts[$0, default: 0] += 1 } }
    }

    /// Gives the processes back and only then calls `handBack`, which lets
    /// their own engine go. With no output to tell that happens right here;
    /// otherwise away from the caller, which may be the main thread. The group
    /// is done once both have happened.
    func release(_ objects: [AudioObjectID], then handBack: @escaping () -> Void) -> DispatchGroup {
        let group = DispatchGroup()
        let drop = { [self] in
            objects.forEach { object in
                counts[object, default: 1] -= 1
                if counts[object, default: 0] <= 0 { counts[object] = nil }
            }
        }
        let alone = lock.withLock {
            guard followers.isEmpty else { return false }
            drop()
            return true
        }
        if alone {
            handBack()
        } else {
            queue.async(group: group) { [self] in
                change(drop)
                handBack()
            }
        }
        return group
    }

    /// Any thread but the main one.
    func setProcessors(_ objects: [AudioObjectID]) {
        change { processors = Set(objects) }
    }

    /// The processes to leave out now.
    var current: [AudioObjectID] { lock.withLock { left } }

    /// `update` hears every change from now on, and first the list of now when
    /// it is no longer the `known` one. That goes in turn too: told outside, it
    /// could undo a newer one and leave an app out that nobody plays any more.
    func follow(_ follower: AnyObject, since known: [AudioObjectID], _ update: @escaping ([AudioObjectID]) -> Void) {
        delivery.withLock {
            let now = lock.withLock {
                followers[ObjectIdentifier(follower)] = update
                return left
            }
            if now != known { update(now) }
        }
    }

    func unfollow(_ follower: AnyObject) {
        lock.withLock { followers[ObjectIdentifier(follower)] = nil }
    }

    private var left: [AudioObjectID] { processors.union(counts.keys).sorted() }

    private func change(_ body: () -> Void) {
        delivery.withLock {
            let told: (objects: [AudioObjectID], followers: [([AudioObjectID]) -> Void]) = lock.withLock {
                let before = left
                body()
                return left == before ? ([], []) : (left, Array(followers.values))
            }
            told.followers.forEach { $0(told.objects) }
        }
    }
}

/// What plays an output at the level chosen for it. The output itself is muted
/// for every app for as long as one of these exists, playing or not, so
/// nothing is heard at full level while one waits, breaks or is replaced.
protocol SoftwareOutputPath: AnyObject {
    var gain: Float { get set }
    /// Moves for as long as the output is being played.
    var callbacks: UInt64 { get }
    /// Started, with nothing to play yet.
    var isWaiting: Bool { get }
    var requiresRebuild: Bool { get }
    /// Puts it back to waiting for the next sound.
    func rest(onFailure: @escaping () -> Void)
    func stop()
}

/// The outputs whose level this app makes: what each one is set to, and the
/// path that plays it. An output at full level has no path and costs nothing;
/// a path with nothing to play waits without running. Main thread only.
final class SoftwareOutputVolume {
    enum Permission { case granted, denied, unknown }

    struct Environment {
        /// Builds a path away from the main thread and answers on it.
        var build: (_ uid: String, _ gain: Float, _ done: @escaping ((any SoftwareOutputPath)?) -> Void) -> Void
        var permission: () -> Permission
        /// Asks the person and answers on the main thread.
        var askPermission: (_ done: @escaping (Bool) -> Void) -> Void
        var now: () -> Double = { ProcessInfo.processInfo.systemUptime }
        var after: (_ delay: Double, _ run: @escaping () -> Void) -> Void = { delay, run in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: run)
        }
    }

    private final class Output {
        var level: SoftwareOutputLevel
        var path: (any SoftwareOutputPath)?
        /// The build under way, if any. One that lands late finds another.
        var building: UUID?
        /// Away since the path was built, which the path did not survive.
        var hasReturned = false
        /// Builds in a row that did not lead to a lasting sound.
        var failures = 0
        var builtAt = 0.0
        var retryAt: Double?
        /// Nothing more is tried until the person, a wake or the output
        /// itself gives a reason to.
        var gaveUp = false
        var observation: MixerRoutingSupport.EngineRenderObservation?
        var silence: MixerRoutingSupport.EngineSilence?
        var untouchedSince: Double?

        init(level: SoftwareOutputLevel) { self.level = level }
    }

    /// How long a path stays at full level before it goes. Dragging through
    /// the top must not take it apart and build it again.
    static let untouchedWindow = 2.0
    static let attempts = 3

    private let defaults: UserDefaults
    private let environment: Environment
    /// A level changed on its own, or a path came to be or gave up.
    var onChange: () -> Void = {}
    /// The person refused, or has not answered, so no path can be built.
    private(set) var lacksPermission = false

    private var outputs: [String: Output] = [:]
    private var present: Set<String> = []
    private var playing: Set<String> = []
    private var asking = false
    private var granted = false

    init(defaults: UserDefaults = .standard, environment: Environment) {
        self.defaults = defaults
        self.environment = environment
    }

    /// The outputs that have a path, playing or waiting.
    var active: Set<String> { Set(outputs.filter { $0.value.path != nil }.keys) }

    /// What the output plays at: full level, too, when it could not be lowered.
    func level(of uid: String) -> SoftwareOutputLevel { heard(output(uid)) }

    /// With a path that stopped working the output stays silent, and shows as
    /// muted, rather than blast. Without one it plays at full level whatever
    /// this app says, so it says that.
    private func heard(_ output: Output) -> SoftwareOutputLevel {
        guard output.gaveUp else { return output.level }
        return output.path == nil ? .untouched : output.level.setting(volume: nil, muted: true)
    }

    /// The outputs without a volume of their own that are connected, and the
    /// ones something is playing on. Returns when to look again.
    func update(present next: Set<String>, playing: Set<String>) -> Double? {
        for uid in next.subtracting(present) {
            guard let output = outputs[uid] else { continue }
            output.hasReturned = output.path != nil
            tryAgain(output, uid)
        }
        present = next
        self.playing = playing
        return check()
    }

    /// The slider or a key. Something that failed before is tried again.
    func set(volume: Double?, muted: Bool?, of uid: String) -> Double? {
        let output = output(uid)
        let level = heard(output).setting(volume: volume, muted: muted)
        output.level = level
        tryAgain(output, uid)
        lacksPermission = false
        save(level, of: uid)
        return check(uid)
    }

    /// Looks after every connected output. Returns when to look again, nil
    /// when nothing is being waited for.
    func check() -> Double? {
        present.sorted().compactMap(check).min()
    }

    /// A path that waits may wait on a device that did not survive the sleep.
    func woke() {
        for (uid, output) in outputs {
            output.observation = nil
            tryAgain(output, uid)
            if let path = output.path, path.isWaiting { rest(path, uid) }
        }
    }

    private func tryAgain(_ output: Output, _ uid: String) {
        output.gaveUp = false
        output.failures = 0
        output.retryAt = nil
        apply(output, uid)
    }

    /// Lets every path go, and with it every output back to full level: right
    /// away when the app quits, and after the rise otherwise. The levels are kept.
    func stop(fading: Bool = false) {
        let paths = outputs.values.compactMap(\.path)
        for uid in outputs.keys { SoftwareOutputLevels.box(for: uid).value = 1 }
        if fading, !paths.isEmpty {
            paths.forEach { $0.gain = 1 }
            environment.after(SoftwareOutputRamp.secondsToFull + 0.1) { paths.forEach { $0.stop() } }
        } else {
            paths.forEach { $0.stop() }
        }
        outputs.removeAll()
        present = []
        playing = []
        lacksPermission = false
    }

    private func check(_ uid: String) -> Double? {
        let output = output(uid)
        let now = environment.now()
        guard present.contains(uid), !output.gaveUp else { return nil }
        if output.level.isUntouched {
            guard output.path != nil else { return nil }
            let since = output.untouchedSince ?? now
            output.untouchedSince = since
            let left = Self.untouchedWindow - (now - since)
            guard left <= 0 else { return left }
            drop(output)
            return nil
        }
        output.untouchedSince = nil
        guard output.building == nil else { return nil }
        guard let path = output.path, !path.requiresRebuild, !output.hasReturned else { return build(output, uid, now) }

        var delay: Double?
        switch MixerRoutingSupport.engineRenderVerdict(previous: output.observation, cycles: path.callbacks,
                                                       isPlaying: playing.contains(uid), now: now) {
        case .note(let observation, let recheckAfter):
            // A block or two before it stalls again is no recovery.
            if let previous = output.observation, previous.cycles != observation.cycles,
               now - output.builtAt > 2 * MixerRoutingSupport.engineRenderStallWindow { output.failures = 0 }
            output.observation = observation
            delay = recheckAfter
        case .stalled(let recheckAfter):
            delay = recheckAfter
        case .wedged:
            output.observation = nil
            return failed(output, uid, now)
        case nil:
            output.observation = nil
        }
        let verdict = MixerRoutingSupport.engineSilenceVerdict(previous: output.silence, sounds: 0,
                                                               isPlaying: playing.contains(uid),
                                                               isWaiting: path.isWaiting, now: now)
        output.silence = nil
        switch verdict {
        case .wait(let silence, let recheckAfter):
            output.silence = silence
            delay = min(delay ?? recheckAfter, recheckAfter)
        case .rest: rest(path, uid)
        case .atRest, nil: break
        }
        return delay
    }

    private func build(_ output: Output, _ uid: String, _ now: Double) -> Double? {
        if let retryAt = output.retryAt, retryAt > now { return retryAt - now }
        switch granted ? .granted : environment.permission() {
        case .granted: break
        case .denied:
            lacksPermission = true
            giveUp(output, uid)
            return nil
        case .unknown:
            ask()
            return nil
        }
        // Two paths would play the output twice while one replaces the other.
        output.path?.gain = 0
        output.retryAt = nil
        let token = UUID()
        output.building = token
        environment.build(uid, output.level.gain) { [weak self, weak output] path in
            guard let self, let output, output.building == token, self.outputs[uid] === output else {
                path?.stop()
                return
            }
            output.building = nil
            if let path {
                let previous = output.path
                output.path = path
                output.builtAt = self.environment.now()
                output.hasReturned = false
                output.observation = nil
                output.silence = nil
                self.lacksPermission = false
                self.apply(output, uid)
                previous?.stop()
            } else {
                _ = self.failed(output, uid, self.environment.now())
            }
            self.onChange()
        }
        return nil
    }

    private func ask() {
        guard !asking else { return }
        asking = true
        environment.askPermission { [weak self] granted in
            guard let self else { return }
            self.asking = false
            self.granted = granted
            if !granted {
                self.lacksPermission = true
                for (uid, output) in self.outputs where output.path == nil && !output.level.isUntouched {
                    self.giveUp(output, uid)
                }
            }
            self.onChange()
        }
    }

    /// A few tries, further apart each time, since a device that renegotiates
    /// refuses for a moment.
    private func failed(_ output: Output, _ uid: String, _ now: Double) -> Double? {
        output.failures += 1
        guard output.failures < Self.attempts else {
            giveUp(output, uid)
            onChange()
            return nil
        }
        output.hasReturned = output.path != nil
        let delay = 0.5 * pow(4, Double(output.failures - 1))
        output.retryAt = now + delay
        return delay
    }

    private func giveUp(_ output: Output, _ uid: String) {
        output.gaveUp = true
        apply(output, uid)
    }

    private func rest(_ path: any SoftwareOutputPath, _ uid: String) {
        path.rest { [weak self, weak path] in
            DispatchQueue.main.async {
                guard let self, let path, let output = self.outputs[uid], output.path === path else { return }
                output.hasReturned = true
                self.onChange()
            }
        }
    }

    private func drop(_ output: Output) {
        output.path?.stop()
        output.path = nil
        output.building = nil
        output.hasReturned = false
        output.observation = nil
        output.silence = nil
        output.untouchedSince = nil
    }

    private func apply(_ output: Output, _ uid: String) {
        let gain = heard(output).gain
        output.path?.gain = gain
        SoftwareOutputLevels.box(for: uid).value = gain
    }

    private func output(_ uid: String) -> Output {
        if let output = outputs[uid] { return output }
        let muted = defaults.stringArray(forKey: DefaultsKey.softwareOutputsMuted)?.contains(uid) == true
        let output = Output(level: SoftwareOutputLevel(
            saved: defaults.dictionary(forKey: DefaultsKey.softwareOutputLevels)?[uid], muted: muted))
        outputs[uid] = output
        SoftwareOutputLevels.box(for: uid).value = output.level.gain
        return output
    }

    private func save(_ level: SoftwareOutputLevel, of uid: String) {
        var levels = defaults.dictionary(forKey: DefaultsKey.softwareOutputLevels) ?? [:]
        levels[uid] = MixerRoutingSupport.isUnity(level.volume) ? nil : level.volume
        var muted = Set(defaults.stringArray(forKey: DefaultsKey.softwareOutputsMuted) ?? [])
        if level.muted { muted.insert(uid) } else { muted.remove(uid) }
        if levels.isEmpty { defaults.removeObject(forKey: DefaultsKey.softwareOutputLevels) }
        else { defaults.set(levels, forKey: DefaultsKey.softwareOutputLevels) }
        if muted.isEmpty { defaults.removeObject(forKey: DefaultsKey.softwareOutputsMuted) }
        else { defaults.set(muted.sorted(), forKey: DefaultsKey.softwareOutputsMuted) }
    }
}
