// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Accelerate
import AppKit
import AudioToolbox
import Combine
import CoreAudio
import Darwin

struct MixerOutputDevice: Identifiable, Equatable {
    let id: String
    let uid: String
    let name: String
    let isDefault: Bool
    let isHeadphones: Bool
    let isAirPlay: Bool
    let canBeDefaultOutput: Bool
    let canBeDefaultSystemOutput: Bool
    /// A monitor or TV on HDMI or DisplayPort without a volume of its own,
    /// which this app can give one (`SoftwareOutputVolume`).
    var takesSoftwareVolume = false
    let priorityTier: MixerRoutingSupport.PriorityTier
    let audioObjectID: AudioObjectID
}

/// One app in the mixer: every audio-producing process it is responsible for,
/// rolled into a single row.
struct MixerApp: Identifiable, Equatable {
    /// Identifies the row and its engine while the app runs.
    let id: String
    /// The key this row's volume and route are saved under: bundle id, or
    /// display name for a process without one. Nil when neither exists; such
    /// a row is still listed and adjustable, but writes nothing to disk.
    let persistenceID: String?
    let ownerPid: pid_t
    let name: String
    let audioObjects: [AudioObjectID]
    /// True while the app is actually emitting sound right now (shown as a
    /// live indicator). Apps appear in the mixer even when momentarily silent,
    /// as long as they hold an audio connection.
    let isPlaying: Bool
    /// The app's audio is left untouched: no slider or routing, unity volume.
    /// Keep its row visible so its absence doesn't read as a bug.
    var isBypassed: Bool = false
    /// Discord and Teams can opt back into volume control when not sharing audio.
    var supportsVolumeOverride: Bool = false
    /// A manual universal switch found this process still playing elsewhere.
    /// Keep its route at unity too, without saving a per-app device preference.
    var universalOutputRouteUID: String? = nil
    var selectedOutputDeviceUID: String?
    var effectiveOutputDeviceUID: String?
    var outputDeviceUnavailable: Bool
    var volume: Double
    /// −1 (left) … 0 (centre) … +1 (right). Like the volume, resolved from
    /// what is saved when the row is published.
    var pan: Double = 0
    /// The app has Audio Unit effects, which only an engine can play.
    var hasEffects: Bool = false

    var identity: MixerRowIdentity {
        MixerRowIdentity(rowID: id, persistenceID: persistenceID)
    }
}

/// An app the user took out of the mixer list, remembered by name so it can
/// be brought back even while it is not running.
struct MixerHiddenApp: Identifiable, Equatable {
    let id: String
    let name: String

    func displayName(otherAudioName: String) -> String {
        id == MixerRoutingSupport.otherAudioPersistenceID ? otherAudioName : name
    }
}

/// Per-app volume control, something macOS does not offer natively.
///
/// For every app the user turns down or routes to a specific output, a muted
/// CoreAudio process tap removes the app's sound from the original output, and
/// an aggregate device re-renders the tapped stream with the chosen gain. Apps
/// already following the system default at 100% need no new tap. An existing
/// tap can stay active as the slider crosses 100% during playback.
final class AppVolumeMixer: ObservableObject {
    static let shared = AppVolumeMixer()

    static var isSupported: Bool {
        if #available(macOS 14.4, *) { return true }
        return false
    }

    /// Volumes run 0...2: 1.0 is 100% (unity gain), up to 2.0 is a
    /// 200% boost for sources that play too quietly.
    static let maxVolume: Double = 2.0

    @Published var apps: [MixerApp] = []
    @Published var outputDevices: [MixerOutputDevice] = []
    @Published var currentOutputDeviceUID: String? {
        didSet {
            if currentOutputDeviceUID != oldValue, outputControlDeviceID != nil {
                removeOutputControlListeners()
            }
        }
    }

    @Published var currentSystemSoundOutputDeviceUID: String?
    @Published var systemOutputVolume: Double?
    @Published var systemOutputMuted: Bool?
    @Published var canToggleOutputMute = false
    /// A USB output can have a working slider with only a virtual main volume.
    var volumeStepsNeedNativeKeys = false
    /// The output's volume and mute as CoreAudio reports them. The published
    /// pair above shows the monitor's speakers instead while one carries the
    /// sound; see `republishSystemOutput()`.
    var coreAudioOutputVolume: Double? = nil { didSet { republishSystemOutput() } }
    var coreAudioOutputMuted: Bool? = nil { didSet { republishSystemOutput() } }
    /// The monitor whose speakers carry the sound, when its speakers are on and
    /// macOS cannot set that output's volume. Kept current by the brightness service.
    var monitorOutput: BrightnessSupport.MonitorSpeakerOutput? = nil {
        didSet { republishSystemOutput() }
    }

    /// The outputs whose level this app makes itself, once there is one.
    var softwareOutputs: SoftwareOutputVolume?
    /// The level of the output in use when it is one of those.
    var softwareOutput: SoftwareOutputLevel? = nil {
        didSet {
            guard softwareOutput != oldValue else { return }
            SoftwareOutputLevels.ownSounds = softwareOutput?.gain ?? 1
            refreshMonitorOutput()
            republishSystemOutput()
            // The volume keys do nothing by themselves on such an output.
            if (softwareOutput == nil) != (oldValue == nil) {
                PreciseVolumeRollerService.shared.syncWithPreferences()
            }
        }
    }

    @Published var outputSwitchError: String?
    /// Set when tap creation fails with a permission error, so the panel can
    /// point at the System Audio Recording consent.
    @Published var needsPermission = false
    /// Apps kept out of the list, including the Finder when its
    /// own toggle hides it, so the panel can offer to bring any of them back.
    @Published var hiddenApps: [MixerHiddenApp] = []

    @Published var engines: [String: any GainEngine] = [:]
    /// Arbitrates the engine builds running off-main: it suppresses duplicate
    /// builds while a slider keeps dragging, and discards a build that lands
    /// after the mixer moved on (which would leave two live taps on one app).
    var builds = MixerEngineBuilds()
    /// When each row's engine last changed, so a row whose audio objects
    /// flicker is rebuilt once instead of once per notification.
    var engineChangeAt: [String: Double] = [:]
    /// When each row's audio last went away. Kept apart from the change stamp
    /// above: the wait before letting a tap go has to be measured from the
    /// moment the audio disappeared, not from whenever the tap was built.
    var objectsLostAt: [String: Double] = [:]
    /// Rows a tap without output could not keep silent. An engine on their
    /// output does it instead.
    var mutedThroughOutput: Set<String> = []
    /// The last render count seen for each row's engine, so reconciliation
    /// can tell an engine that is rendering from one the HAL quietly stopped
    /// driving after sleep or a device reconfiguration.
    var engineRenderProgress: [String: MixerRoutingSupport.EngineRenderObservation] = [:]
    /// A dead audio path gets one replacement. If that exact replacement also
    /// never renders, the row stays untapped so system audio fails open.
    var engineRecovery = MixerEngineRecovery()
    var configurationRepairs: [String: CFAbsoluteTime] = [:]
    var reconcileSchedule = MixerReconcileSchedule()
    /// Volumes and routes of rows without a bundle id: adjustable while the
    /// process runs, never written to disk.
    var sessionVolumes: [String: Double] = [:]
    var sessionRoutes: [String: String] = [:]
    var sessionPans: [String: Double] = [:]
    /// A manual "all apps" choice only changes the system default. Kept as a
    /// request, it moved apps still on another output to the default, which
    /// also caught apps playing through an output of their own, such as a
    /// call on a headset, and it outlived the session. The routing that reads
    /// it stays dormant until it can tell those apps apart; an app that keeps
    /// its old device can be given an output of its own, which holds at 100%.
    var universalOutputDeviceUID: String? {
        nil
    }
    var lastAudibleVolume: [String: Double] = [:]
    var listenerInstalled = false
    /// Device priority needs the output/default substrate without per-app
    /// process discovery. A feature transition restarts the listener set when
    /// this mode changes, so priority-only operation never scans processes.
    var processMonitoringEnabled = false
    /// Whether this mixer started AirPlay tracking. Only then is there a
    /// manager to stop: creating one loads the private routing stack, which
    /// audio priority and the output switcher alone never need.
    var airPlayActive = false
    /// The global HAL listeners (devices, default output, process list), kept
    /// so stop() can remove each one again when the mixer leaves the hub.
    var globalListeners: [AudioObjectPropertySelector] = []
    /// Running-state listeners per live process object, kept so every
    /// registration can be removed when the process disappears.
    var runningListeners: [AudioObjectID: Set<AudioObjectPropertySelector>] = [:]
    /// The default in the last accepted snapshot, even when subscriptions failed.
    var outputControlDeviceID: AudioObjectID?
    var outputControlListenerAddresses: [AudioObjectPropertyAddress] = []
    var outputControlListenerDevice: AudioObjectID? {
        outputControlListenerAddresses.isEmpty ? nil : outputControlDeviceID
    }
    var outputControlRefreshGeneration = 0
    var nativeKeyReadGeneration: Int?
    var stopped = false
    /// Waking can invalidate a live tap without an audio notification, so it
    /// requests a fresh snapshot and restarts the render observations.
    var wakeObserver: NSObjectProtocol?
    var lastAutomaticLoweredOutputUID: String?
    /// The output volume as it was before the headphone disconnect protection
    /// lowered it, so the speakers can be handed back the way they were found.
    var loweredOutput: LoweredOutput?
    var refreshPending = false
    var lastListenerRefreshAt: CFAbsoluteTime = 0
    /// Decides which HAL pass gets to publish: one reader at a time, and a
    /// pass the mixer no longer wants is dropped rather than publishing state
    /// that is already out of date.
    var refresh = MixerRefreshCoordinator()
    let buildQueue = DispatchQueue(label: "com.ryzenstatus.utils.mixer", qos: .userInitiated)
    /// Every CoreAudio property read runs here, and every HAL notification is
    /// delivered here. Reads serialize behind the audio daemon's device state,
    /// so while a device is being reconfigured (headphones pairing, an
    /// interface renegotiating, a display with audio waking) a single read can
    /// wait for as long as the daemon holds that device — and a reconfiguration
    /// is exactly what fires the listeners in the first place.
    ///
    /// Deliberately not `buildQueue`: creating a tap and its aggregate device
    /// takes far longer than reading a property, and the panel must never wait
    /// behind one to learn which devices exist.
    enum OutputKeyResult: Equatable {
        case applied, superseded, unconfirmed, fallback
        var handled: Bool { self != .fallback }
    }

    struct OutputAdjustment {
        let device: AudioObjectID
        let lifetime: UUID
        let keyGeneration: Int
        var volume: Double?
        var muted: Bool?
        var step: OutputStep?
        var completion: (OutputKeyResult) -> Void
    }
    var pendingOutputAdjustment: OutputAdjustment?
    var outputWriteInFlight: OutputAdjustment?
    /// One volume or mute key waiting on the output's own reading. A nil
    /// `level` toggles mute.
    struct OutputStep {
        let level: ((Double) -> Double)?
        let completion: (OutputKeyResult) -> Void
    }
    struct OutputKeyWrite {
        let adjustment: OutputAdjustment
        let expectedVolume: Double?
        var volumeTolerance: Double = 0.0001
        let muted: Bool?
        let volumeWritten: Bool
        var muteWritten = false
    }
    var queuedOutputSteps: [OutputStep] = []
    var outputStepReadInFlight = false
    var outputStepReadGeneration = 0
    let outputControlLock = NSLock()
    var outputControlLifetime = UUID()
    var currentOutputControlLifetime: UUID {
        outputControlLock.withLock { outputControlLifetime }
    }
    var outputKeyGeneration = 0
    var currentOutputKeyGeneration: Int {
        outputControlLock.withLock { outputKeyGeneration }
    }
    /// Protected by outputControlLock. Volume and mute share native ordering
    /// once a hardware write or conversion has fallen back for this lifetime.
    var nativeOutputKeyLifetime: UUID?
    let halQueue = DispatchQueue(label: "com.ryzenstatus.utils.mixer.hal", qos: .userInitiated)

    private init() {}

    /// What the audio system calls when something changes.
    ///
    /// Deliberately the smallest possible answer: the system decides which
    /// thread this arrives on and it is not always the same one, so all it
    /// does is ask the main thread for a refresh and return. Everything the
    /// refresh then reads from the audio system happens away from the main
    /// thread.
    ///
    /// This is the plain callback rather than the closure form on purpose.
    /// Handing a closure back to be removed never matches the one that was
    /// registered: the call answers that it worked and the listener stays,
    /// which measured as two live registrations after one removal and one
    /// re-registration. Matching on this function and the pointer below works.
    static let listenerCallback: AudioObjectPropertyListenerProc = { _, _, _, client in
        guard let client else { return noErr }
        let mixer = Unmanaged<AppVolumeMixer>.fromOpaque(client).takeUnretainedValue()
        DispatchQueue.main.async { mixer.scheduleListenerRefresh() }
        return noErr
    }

    static let outputControlListenerCallback: AudioObjectPropertyListenerProc = {
        device, _, _, client in
        guard let client else { return noErr }
        let mixer = Unmanaged<AppVolumeMixer>.fromOpaque(client).takeUnretainedValue()
        DispatchQueue.main.async { mixer.scheduleOutputControlRefresh(for: device) }
        return noErr
    }

    /// Some HAL versions change IsRunningOutput without sending its listener
    /// notification. IsRunning also reports output IO starting and stopping;
    /// keep both because input IO can already be running when output changes.
    static let runningListenerSelectors: [AudioObjectPropertySelector] = [
        kAudioProcessPropertyIsRunningOutput, kAudioProcessPropertyIsRunning,
        kAudioProcessPropertyDevices,
    ]

    static let listenerRefreshInterval: CFAbsoluteTime = 0.2

    static let outputVolumeSelectors: [AudioObjectPropertySelector] = [
        kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
        kAudioDevicePropertyVolumeScalar,
    ]
}

// MARK: - Tap engine

/// Availability-erased face of the engine, so the mixer can store engines on
/// any macOS while the implementation requires 14.4.
protocol GainEngine: AnyObject {
    var gain: Float { get set }
    /// −1 (left) … +1 (right). An engine that cannot pan ignores it.
    var pan: Float { get set }
    /// Where insert effects plug in, nil for an engine that cannot run them.
    var inserts: MixerInserts? { get }
    /// The rate the engine renders at, which its effects have to match.
    var renderSampleRate: Double { get }
    /// Measures what the engine plays, nil for one that cannot be metered.
    var outputProbe: MixerOutputProbe? { get }
    var tappedObjects: [AudioObjectID] { get }
    var outputDeviceUID: String { get }
    /// The hardware output that clocks an engine streaming elsewhere (AirPlay),
    /// nil for an engine that plays on `outputDeviceUID` itself.
    var clockDeviceUID: String? { get }
    /// True when keeping the tap would play on the app's own output.
    var capturesOnlyTargetOutput: Bool { get }
    /// Whether the tap has given anything but silence since it was made.
    var hasHeardSound: Bool { get }
    /// True for a tap read by an aggregate with no output device, kept only
    /// to mute an app at volume 0.
    var isMuteOnly: Bool { get }
    /// How many IO callbacks the engine has completed. A count that stops
    /// moving while the tapped app is playing means the aggregate is no
    /// longer rendering, so the tap can only mute.
    var renderCycles: UInt64 { get }
    var requiresRebuild: Bool { get }
    /// Whether the engine is running, and how it stops while its app is silent.
    var io: MixerTapIO { get }
    /// The silence being timed, nil while the app plays. Main thread.
    var silence: MixerRoutingSupport.EngineSilence? { get set }
    /// When its app was turned down to 0, nil above that. Main thread.
    var mutedAt: Double? { get set }
    /// Puts the engine back to waiting for its app's next sound, away from the
    /// calling thread. `onFailure` runs when the device would not start again.
    func rest(onFailure: @escaping () -> Void)
    /// Reads again the output the app plays to, in case a move went
    /// unannounced, and corrects the tap's level for it. Unless `immediately`,
    /// at most once a second, however often it is asked.
    func refreshLevelCompensation(immediately: Bool)
    func stop()
}

extension GainEngine {
    var requiresRebuild: Bool { false }
    var pan: Float { get { 0 } set {} }
    var inserts: MixerInserts? { nil }
    var renderSampleRate: Double { 0 }
    var outputProbe: MixerOutputProbe? { nil }
    var capturesOnlyTargetOutput: Bool { false }
    var hasHeardSound: Bool { false }
    var isMuteOnly: Bool { false }
    var mutedAt: Double? { get { nil } set {} }
}

/// Keeps a tap's level correct for the outputs its processes play to.
///
/// The stereo mixdown tap loses level according to that output
/// (`MixerRoutingSupport.tapLevelCompensation`), and the app can move to
/// another one while the engine keeps running, as when headphones take over
/// from a TV. Each move is announced on the app's process objects, so the
/// correction is read again at once, off the audio thread. Without that, an
/// app moving from a wide output to a stereo one would play several times
/// too loud until something else refreshed it.
///
/// A tap that mixes every process but a few, like the screen recorder's,
/// follows them as they come and go, since a video started mid recording can
/// play through a process that was not there before. Only the processes that
/// arrived or left change their listeners, and a change that leaves the
/// watch's processes as they were costs no read.
final class LevelCompensationWatch {
    /// Touched only on `queue` once the watch follows the process list.
    private var objects: [AudioObjectID]
    /// Set when the watch follows every process but these.
    private let excluded: Set<AudioObjectID>?
    private let store: (Float) -> Void
    private let onSoleOutputChange: ((AudioObjectID?) -> Void)?
    /// Guards the listener bookkeeping, which a followed process list
    /// changes on `queue` while `stopListening` may run on a teardown queue.
    private let listenLock = NSLock()
    private var listenedObjects: [AudioObjectID] = []
    private var listensToProcessList = false
    private var client: UnsafeMutableRawPointer?
    /// One read waits at most, however often a slider drag or a burst of
    /// announcements asks for one. An urgent request among them is read even
    /// when the last read is recent.
    private let pendingLock = NSLock()
    var refreshPending = false
    private var immediatePending = false
    /// Serial, so two reads in a row cannot land out of order, and one per
    /// engine, so a read waiting on an output that is being reconfigured
    /// never holds back another engine's correction. The two values below
    /// are touched only on it.
    private let queue = DispatchQueue(label: "com.ryzenstatus.utils.mixer.level",
                                      qos: .userInitiated)
    private var lastDevices = Set<AudioObjectID>()
    private var lastSoleOutput: AudioObjectID?
    private var lastReadAt: CFAbsoluteTime = 0

    /// How long an engine being built waits for its first read. Long enough
    /// for any output that answers, short enough that one being reconfigured
    /// never holds the shared build queue behind it.
    private static let firstReadWait = DispatchTimeInterval.milliseconds(50)
    private let firstRead = DispatchSemaphore(value: 0)

    private init(objects: [AudioObjectID], excluded: Set<AudioObjectID>? = nil,
                 onSoleOutputChange: ((AudioObjectID?) -> Void)? = nil,
                 store: @escaping (Float) -> Void) {
        self.objects = objects
        self.excluded = excluded
        self.onSoleOutputChange = onSoleOutputChange
        self.store = store
    }

    /// Listens first and reads after, so a move made while the engine was
    /// being built is already in the first value. The read runs on the
    /// watch's own queue like every later one, while the engine builds the
    /// rest, and `waitForFirstRead` awaits it only briefly. Until it lands,
    /// or for an app that plays nowhere yet, the app plays with no
    /// correction and gets it once its output answers or is announced.
    static func started(objects: [AudioObjectID],
                        onSoleOutputChange: ((AudioObjectID?) -> Void)? = nil,
                        store: @escaping (Float) -> Void) -> LevelCompensationWatch {
        let watch = LevelCompensationWatch(objects: objects, onSoleOutputChange: onSoleOutputChange, store: store)
        let client = Unmanaged.passRetained(watch).toOpaque()
        for object in objects {
            var address = Self.address
            if AudioObjectAddPropertyListener(object, &address, Self.listener, client) == noErr {
                watch.listenedObjects.append(object)
            }
        }
        if watch.listenedObjects.isEmpty {
            Unmanaged<LevelCompensationWatch>.fromOpaque(client).release()
        } else {
            watch.client = client
        }
        watch.queue.async {
            watch.read()
            watch.firstRead.signal()
        }
        return watch
    }

    /// Follows every process but these, read the same way. The process list
    /// is listened to first, so a process that arrives while the first read
    /// runs is not missed.
    static func started(everyProcessExcept excluded: [AudioObjectID],
                        store: @escaping (Float) -> Void) -> LevelCompensationWatch {
        let watch = LevelCompensationWatch(objects: [], excluded: Set(excluded), store: store)
        let client = Unmanaged.passRetained(watch).toOpaque()
        watch.client = client
        var address = Self.processListAddress
        watch.listensToProcessList = AudioObjectAddPropertyListener(
            AudioObjectID(kAudioObjectSystemObject), &address, Self.listener, client) == noErr
        watch.queue.async {
            _ = watch.followProcessList()
            watch.read()
            watch.firstRead.signal()
        }
        return watch
    }

    /// Called once, just before the engine starts rendering.
    func waitForFirstRead() {
        _ = firstRead.wait(timeout: .now() + Self.firstReadWait)
    }

    func refresh(immediately: Bool) {
        let queued = pendingLock.withLock {
            immediatePending = immediatePending || immediately
            guard !refreshPending else { return false }
            refreshPending = true
            return true
        }
        guard queued else { return }
        queue.async { [self] in
            // Cleared before the read, so a move announced during it is read too.
            let immediately = pendingLock.withLock {
                defer {
                    refreshPending = false
                    immediatePending = false
                }
                return immediatePending
            }
            guard MixerRoutingSupport.tapLevelReadIsDue(
                immediately: immediately,
                sinceLastRead: CFAbsoluteTimeGetCurrent() - lastReadAt) else { return }
            read()
        }
    }

    /// Removes the listeners on the engines' teardown queue, since a wedged
    /// HAL can park the removal. Weak, because the queue can keep a finished
    /// block alive long after it ran, and the listener retain already holds
    /// the watch until the removal.
    func stop() {
        // No tap, and so no watch, exists before macOS 14.4.
        guard #available(macOS 14.4, *) else { return }
        TapGainEngine.teardownQueue.addOperation { [weak self] in self?.stopListening() }
    }

    /// A removal the HAL refuses keeps this small object alive: a late
    /// callback is safer than one into released memory. A process that
    /// already quit is the exception, because the HAL no longer knows its
    /// object and nothing can call back on it.
    private func stopListening() {
        let (client, listened, processList) = listenLock.withLock {
            defer {
                self.client = nil
                listenedObjects.removeAll()
                listensToProcessList = false
            }
            return (self.client, listenedObjects, listensToProcessList)
        }
        guard let client else { return }
        var removedAll = true
        for object in listened {
            var address = Self.address
            let status = AudioObjectRemovePropertyListener(object, &address, Self.listener, client)
            if status != noErr && status != kAudioHardwareBadObjectError {
                removedAll = false
            }
        }
        if processList {
            var address = Self.processListAddress
            if AudioObjectRemovePropertyListener(AudioObjectID(kAudioObjectSystemObject), &address,
                                                 Self.listener, client) != noErr {
                removedAll = false
            }
        }
        if removedAll { Unmanaged<LevelCompensationWatch>.fromOpaque(client).release() }
    }

    /// Picks up the processes that arrived and lets go of those that left,
    /// answering whether anything changed. Runs on `queue` only.
    private func followProcessList() -> Bool {
        guard let excluded else { return false }
        let current = AppVolumeMixer.audioProcessObjects().filter { $0 != 0 && !excluded.contains($0) }
        guard Set(current) != Set(objects) else { return false }
        objects = current
        listenLock.withLock {
            // Stopped: nothing may be added that no one would remove.
            guard let client else { return }
            let changes = MixerRoutingSupport.listenerChanges(listened: Set(listenedObjects),
                                                              wanted: Set(current))
            listenedObjects.removeAll { object in
                guard changes.remove.contains(object) else { return false }
                var address = Self.address
                let status = AudioObjectRemovePropertyListener(object, &address, Self.listener, client)
                // A process that quit took its listener with it. Any other
                // failure stays tracked, so stop cannot release a client
                // the HAL may still call.
                return status == noErr || status == kAudioHardwareBadObjectError
            }
            for object in changes.add {
                var address = Self.address
                if AudioObjectAddPropertyListener(object, &address, Self.listener, client) == noErr {
                    listenedObjects.append(object)
                }
            }
        }
        return true
    }

    /// Runs on `queue` only.
    private func read() {
        lastReadAt = CFAbsoluteTimeGetCurrent()
        let outputs = objects.map(Self.processOutputDevices(of:))
        let devices = Set(outputs.joined())
        if let onSoleOutputChange {
            let soleOutput = MixerRoutingSupport.soleOutput(processOutputs: outputs) { index in
                var running: UInt32 = 1
                return AppVolumeMixer.read(objects[index], kAudioProcessPropertyIsRunningOutput, &running)
                    && running == 0
            }
            if lastSoleOutput != soleOutput {
                lastSoleOutput = soleOutput
                onSoleOutputChange(soleOutput)
            }
        }
        if let first = MixerRoutingSupport.tapLevelBeforeReading(
            devices: devices,
            lastDevices: lastDevices,
            defaultOutputDevices: devices.isEmpty ? Self.defaultOutputDevices() : []) {
            store(Float(first))
        }
        guard !devices.isEmpty else { return }
        lastDevices = devices
        store(Float(MixerRoutingSupport.tapLevelCompensation(
            streamChannels: devices.map { Self.stereoStreamChannels(of: $0) })))
    }

    /// The outputs a process plays to right now, empty while it plays nothing.
    /// A process on an aggregate lists the devices inside it.
    private static func processOutputDevices(of process: AudioObjectID) -> [AudioObjectID] {
        AppVolumeMixer.objectList(process, address.mSelector, scope: address.mScope)
    }

    /// The default output as an app's own outputs would list it. The devices
    /// inside an aggregate are found by UID, so they are the same device
    /// objects the app reports, never the aggregate's own sub-device objects.
    private static func defaultOutputDevices() -> Set<AudioObjectID> {
        guard let output = AppVolumeMixer.defaultOutputDeviceID() else { return [] }
        return MixerRoutingSupport.outputDevices(of: output,
                                                 subDeviceUIDs: AppVolumeMixer.subDeviceUIDs(of:),
                                                 deviceForUID: AppVolumeMixer.deviceID(forUID:))
    }

    /// Channels of the output stream a stereo app plays into on this device,
    /// which is what the tap's mixdown divides by.
    private static func stereoStreamChannels(of deviceID: AudioObjectID) -> Int? {
        let streams = AppVolumeMixer.outputStreamChannels(of: deviceID)
        guard !streams.isEmpty else { return nil }
        var stereoPair: (UInt32, UInt32) = (1, 2)
        _ = AppVolumeMixer.read(deviceID, kAudioDevicePropertyPreferredChannelsForStereo, &stereoPair,
                                scope: kAudioObjectPropertyScopeOutput)
        return MixerRoutingSupport.stereoStreamChannels(streamChannels: streams,
                                                        preferredLeftChannel: Int(stereoPair.0))
    }

    /// The device list announces changes only on the output scope.
    private static let address = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyDevices,
                                                            mScope: kAudioObjectPropertyScopeOutput,
                                                            mElement: kAudioObjectPropertyElementMain)

    private static let processListAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyProcessObjectList,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)

    private static let listener: AudioObjectPropertyListenerProc = { object, _, _, client in
        guard let client else { return noErr }
        let watch = Unmanaged<LevelCompensationWatch>.fromOpaque(client).takeUnretainedValue()
        if object == AudioObjectID(kAudioObjectSystemObject) {
            watch.queue.async {
                if watch.followProcessList() { watch.refresh(immediately: true) }
            }
        } else {
            watch.refresh(immediately: true)
        }
        return noErr
    }
}

/// A float the audio thread reads while another thread replaces it, one
/// whole value at a time and without a lock.
final class AtomicFloatBox {
    private var bits: Int32

    init(_ value: Float) {
        bits = Int32(bitPattern: value.bitPattern)
    }

    var value: Float {
        get {
            Float(bitPattern: UInt32(bitPattern: OSAtomicAdd32Barrier(0, &bits)))
        }
        set {
            let replacement = Int32(bitPattern: newValue.bitPattern)
            while true {
                let current = OSAtomicAdd32Barrier(0, &bits)
                if OSAtomicCompareAndSwap32Barrier(current, replacement, &bits) { return }
            }
        }
    }
}

/// Observes the contract captured by one IO callback. A format notification
/// suspends rendering immediately; HAL reads happen on a separate queue. A
/// real change leaves the old callback silent until the mixer replaces it.
/// The app's own device list is only a hint: it empties and fills with every
/// pause, and moves for a moment when some other device comes or goes, so a
/// notice about it leaves the sound playing (`MixerTapWhereabouts`).
/// Even a callback still arriving after stop has a retained, inert client.
@available(macOS 14.4, *)
final class MixerTapConfiguration {
    struct Source {
        let device: AudioObjectID
        let stream: AudioObjectID
        let format: MixerTapFormat
    }

    private let tap: AudioObjectID
    private let aggregate: AudioObjectID
    private let objects: [AudioObjectID]
    private let source: Source?
    private let format: MixerTapFormat
    private let sampleRate: Double
    private let outputChannels: [Int]
    private let outputFormats: [AudioObjectID: MixerTapFormat]
    private let onInvalidated: () -> Void
    private let rendering = AtomicFloatBox(1)
    private let invalidated = AtomicFloatBox(0)
    var canRender: Bool { rendering.value != 0 }
    var requiresRebuild: Bool { invalidated.value != 0 }

    private let queue = DispatchQueue(label: "com.ryzenstatus.utils.mixer.format", qos: .userInitiated)
    private let lock = NSLock()
    private var pending = false
    private var immediatePending = false
    var stopped = false
    private var lastReadAt: CFAbsoluteTime = 0
    /// Touched only on `queue`.
    private var whereabouts = MixerTapWhereabouts()
    private var registrations: [(AudioObjectID, AudioObjectPropertyAddress)] = []
    private var client: UnsafeMutableRawPointer?

    init(tap: AudioObjectID, aggregate: AudioObjectID, objects: [AudioObjectID],
         source: Source?, format: MixerTapFormat, sampleRate: Double, outputChannels: [Int],
         outputFormats: [AudioObjectID: MixerTapFormat],
         onInvalidated: @escaping () -> Void) {
        self.tap = tap
        self.aggregate = aggregate
        self.objects = objects
        self.source = source
        self.format = format
        self.sampleRate = sampleRate
        self.outputChannels = outputChannels
        self.outputFormats = outputFormats
        self.onInvalidated = onInvalidated
    }

    @discardableResult
    func start() -> Bool {
        let client = Unmanaged.passRetained(self).toOpaque()
        self.client = client
        var properties: [(AudioObjectID, AudioObjectPropertySelector, AudioObjectPropertyScope)] = [
            (tap, kAudioTapPropertyFormat, kAudioObjectPropertyScopeGlobal),
            (aggregate, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal),
            (aggregate, kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput),
            (aggregate, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput),
        ]
        properties += outputFormats.keys.map {
            ($0, kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal)
        }
        if let source {
            if outputFormats[source.stream] == nil {
                properties.append((source.stream, kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal))
            }
            properties += objects.map { ($0, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput) }
        }
        for (object, selector, scope) in properties {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope,
                                                     mElement: kAudioObjectPropertyElementMain)
            if AudioObjectAddPropertyListener(object, &address, Self.listener, client) == noErr {
                registrations.append((object, address))
            }
        }
        if registrations.isEmpty {
            self.client = nil
            Unmanaged<MixerTapConfiguration>.fromOpaque(client).release()
        }
        guard registrations.count == properties.count else {
            stop()
            return false
        }
        // Close the interval between the initial reads and registration.
        refresh(immediately: true, suspend: true)
        return true
    }

    func refresh(immediately: Bool, suspend: Bool = false) {
        let enqueue = lock.withLock {
            guard !stopped, !requiresRebuild else { return false }
            if suspend { rendering.value = 0 }
            immediatePending = immediatePending || immediately || suspend
            guard !pending else { return false }
            pending = true
            return true
        }
        guard enqueue else { return }
        queue.async { [self] in
            let shouldRead = lock.withLock {
                let immediately = immediatePending
                pending = false
                immediatePending = false
                return !stopped && MixerRoutingSupport.tapLevelReadIsDue(
                    immediately: immediately, sinceLastRead: CFAbsoluteTimeGetCurrent() - lastReadAt)
            }
            guard shouldRead else { return }
            lastReadAt = CFAbsoluteTimeGetCurrent()
            let verdict = whereabouts.verdict(for: reading(), now: ProcessInfo.processInfo.systemUptime)
            let unchanged = verdict != .rebuild
            if case .keep(let recheckAfter?) = verdict {
                queue.asyncAfter(deadline: .now() + recheckAfter) { [weak self] in self?.refresh(immediately: true) }
            }
            let notify = lock.withLock {
                let notify = !stopped && !requiresRebuild && !unchanged
                if !unchanged {
                    rendering.value = 0
                    invalidated.value = 1
                } else if !stopped, !immediatePending, !requiresRebuild {
                    // A new format notification needs its own validation.
                    // A periodic poll may skip its read and cannot resume audio for us.
                    rendering.value = 1
                }
                return notify
            }
            if notify { onInvalidated() }
        }
    }

    private func reading() -> MixerTapWhereabouts.Reading {
        guard formatsAreCurrent() else { return .changed }
        guard let source else { return .unchanged }
        let devices = Set(objects.flatMap {
            AppVolumeMixer.objectList($0, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput)
        })
        // Silence alone does not move the app. A resumed process on a
        // different output needs a new capture even if its target stayed.
        return devices.isEmpty || devices == [source.device] ? .unchanged : .elsewhere
    }

    private func formatsAreCurrent() -> Bool {
        var currentFormat = AudioStreamBasicDescription()
        var currentRate: Float64 = 0
        guard AppVolumeMixer.read(tap, kAudioTapPropertyFormat, &currentFormat),
              MixerTapFormat(currentFormat) == format,
              AppVolumeMixer.read(aggregate, kAudioDevicePropertyNominalSampleRate, &currentRate),
              currentRate == sampleRate,
              AppVolumeMixer.outputStreamChannels(of: aggregate) == outputChannels,
              Set(AppVolumeMixer.outputStreams(aggregate)) == Set(outputFormats.keys) else { return false }
        for (stream, expected) in outputFormats {
            guard AppVolumeMixer.read(stream, kAudioStreamPropertyVirtualFormat, &currentFormat),
                  MixerTapFormat(currentFormat, allowNonInterleaved: true) == expected else { return false }
        }
        if let source {
            guard AppVolumeMixer.read(source.stream, kAudioStreamPropertyVirtualFormat, &currentFormat),
                  MixerTapFormat(currentFormat) == source.format else { return false }
        }
        return true
    }

    func stop() {
        let client = lock.withLock {
            stopped = true
            rendering.value = 0
            defer { self.client = nil }
            return self.client
        }
        guard let client else { return }
        let registrations = self.registrations
        TapGainEngine.teardownQueue.addOperation {
            var removedAll = true
            for (object, storedAddress) in registrations {
                var address = storedAddress
                let status = AudioObjectRemovePropertyListener(object, &address, Self.listener, client)
                if status != noErr && status != kAudioHardwareBadObjectError { removedAll = false }
            }
            if removedAll { Unmanaged<MixerTapConfiguration>.fromOpaque(client).release() }
        }
    }

    private static let listener: AudioObjectPropertyListenerProc = { _, count, addresses, client in
        guard let client else { return noErr }
        let watch = Unmanaged<MixerTapConfiguration>.fromOpaque(client).takeUnretainedValue()
        let changed = UnsafeBufferPointer(start: addresses, count: Int(count)).map(\.mSelector)
        watch.refresh(immediately: true, suspend: MixerTapWhereabouts.suspendsRendering(changed))
        return noErr
    }
}

/// The audio path for one routed app: a muted process tap feeding an aggregate
/// device whose IO proc re-renders the samples scaled by `gain` onto the chosen
/// output device.
@available(macOS 14.4, *)
final class TapGainEngine: GainEngine {
    let tappedObjects: [AudioObjectID]
    let outputDeviceUID: String
    var clockDeviceUID: String? { nil }
    private let matchesNativeOutput = AtomicFloatBox(0)
    var capturesOnlyTargetOutput: Bool { matchesNativeOutput.value != 0 }
    private let heardSound = AtomicFloatBox(0)
    var hasHeardSound: Bool { heardSound.value != 0 }
    var gain: Float {
        get { gainBox.value }
        set { gainBox.value = min(max(newValue, 0), Float(AppVolumeMixer.maxVolume)) }
    }

    private final class AtomicCycleBox {
        private var bits: Int64 = 0
        var value: UInt64 { UInt64(bitPattern: OSAtomicAdd64Barrier(0, &bits)) }
        func increment() { _ = OSAtomicIncrement64Barrier(&bits) }
    }

    /// One linked limiter for every output channel, preallocated so the
    /// realtime thread never allocates. Touched only by the IO proc.
    private final class LimiterBox {
        let lookahead: BoostLookaheadBufferListLimiter
        var fallback = BoostBufferListLimiter()
        init(channelCapacity: Int) {
            lookahead = BoostLookaheadBufferListLimiter(channelCapacity: channelCapacity)
        }

        func reset() {
            lookahead.reset()
            fallback = BoostBufferListLimiter()
        }

        func process(_ output: UnsafeMutableAudioBufferListPointer, release: Float) {
            var frames = Int.max
            for index in 0..<output.count where output[index].mData != nil && output[index].mNumberChannels > 0 {
                frames = min(frames, MixerRender.frames(bytes: output[index].mDataByteSize,
                                                        channels: output[index].mNumberChannels))
            }
            guard frames > 0, frames < Int.max else { return }
            if !lookahead.process(output, frames: frames, release: release) {
                fallback.process(output, frames: frames, release: release)
            }
        }
    }

    private let probe = MixerOutputProbe()
    var outputProbe: MixerOutputProbe? { probe }
    private let insertPoint = MixerInserts()
    var inserts: MixerInserts? { insertPoint }
    private(set) var renderSampleRate: Double = 0

    private let balance = MixerBalance()
    var pan: Float {
        get { balance.pan }
        set { balance.pan = newValue }
    }

    private let gainBox = AtomicFloatBox(1)
    /// Multiplies the gain to give back what the tap took from the app's
    /// output. Same one-float exchange as the gain.
    private let compensationBox = AtomicFloatBox(1)
    private let cycleBox = AtomicCycleBox()
    private let releaseBox = AtomicFloatBox(BoostLimiter.release(sampleRate: 48000))
    var renderCycles: UInt64 { cycleBox.value }
    var requiresRebuild: Bool { configuration?.requiresRebuild ?? false }
    private var tapID = AudioObjectID(0)
    private var aggregateID = AudioObjectID(0)
    private var ioProc: AudioDeviceIOProcID?
    private var configuration: MixerTapConfiguration?
    private var levelWatch: LevelCompensationWatch?
    let io = MixerTapIO()
    var silence: MixerRoutingSupport.EngineSilence?
    /// Whether the outputs this app gives a level to leave the app to this engine.
    private var claimsObjects = false
    let isMuteOnly: Bool
    var mutedAt: Double?

    init?(objects: [AudioObjectID], gain: Float, outputDeviceUID: String, muteOnly: Bool) {
        tappedObjects = objects
        gainBox.value = min(max(gain, 0), Float(AppVolumeMixer.maxVolume))
        self.outputDeviceUID = outputDeviceUID
        isMuteOnly = muteOnly

        if muteOnly {
            guard startMuteReader() else {
                stop()
                return nil
            }
            return
        }

        guard let capture = Self.createTap(objects: objects, outputDeviceUID: outputDeviceUID) else { return nil }
        tapID = capture.id
        let description = capture.description
        // Started before the aggregate, so its first read runs while the
        // aggregate is built. Every failure from here on calls stop().
        let compensation = compensationBox
        if capture.source == nil {
            // A stereo mixdown hears the app on every device. Retaining it at
            // unity is safe only while every process that plays reports our
            // target output.
            let targetDevice = AppVolumeMixer.deviceID(forUID: outputDeviceUID)
            let matches = matchesNativeOutput
            levelWatch = LevelCompensationWatch.started(objects: objects, onSoleOutputChange: { device in
                let wasMatching = matches.value != 0
                let isMatching = device != nil && device == targetDevice
                matches.value = isMatching ? 1 : 0
                if wasMatching && !isMatching {
                    DispatchQueue.main.async { AppVolumeMixer.shared.reconcileAudioConfigurationChanges() }
                }
            }) { compensation.value = $0 }
        } else {
            // The tap captures this device stream only. Its configuration
            // already invalidates the engine when the app changes device.
            matchesNativeOutput.value = 1
        }

        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "RyzenStatus Mixer",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: outputDeviceUID,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputDeviceUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]],
            kAudioAggregateDeviceTapAutoStartKey: true,
        ]
        guard AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID) == noErr,
              aggregateID != 0 else {
            // Fully initialized from here, so deinit calls stop() too. One
            // stop() tears down once and leaves nothing for the second.
            aggregateID = 0
            stop()
            return nil
        }

        let box = gainBox
        let outputLevel = SoftwareOutputLevels.box(for: outputDeviceUID)
        guard let sampleRate = Self.nominalSampleRate(of: aggregateID) else {
            stop()
            return nil
        }
        let outputChannels = AppVolumeMixer.outputStreamChannels(of: aggregateID)
        guard !outputChannels.isEmpty,
              capture.source == nil || outputChannels.reduce(0, +) == capture.format.channels,
              let outputFormats = Self.outputFormats(of: aggregateID) else {
            stop()
            return nil
        }
        let configuration = MixerTapConfiguration(tap: tapID, aggregate: aggregateID, objects: objects,
                                                   source: capture.source, format: capture.format,
                                                   sampleRate: sampleRate, outputChannels: outputChannels,
                                                   outputFormats: outputFormats) {
            DispatchQueue.main.async { AppVolumeMixer.shared.reconcileAudioConfigurationChanges() }
        }
        self.configuration = configuration
        let ramp = TapLevelRamp()
        let appliedGain = MixerRender.AppliedGain()
        // A boost pushes loud samples past full scale, and clamping the
        // overshoot flattens every peak into audible crackle.
        // The limiter turns the whole signal down for just the moment a peak
        // would not fit, so a boosted app gets louder without distorting.
        let limiterBox = LimiterBox(
            channelCapacity: max(2, outputChannels.reduce(0, +)))
        releaseBox.value = BoostLimiter.release(sampleRate: sampleRate)
        let release = releaseBox
        let cycles = cycleBox
        let heardSound = self.heardSound
        let balance = self.balance
        let inserts = insertPoint
        let probe = self.probe
        let io = self.io
        renderSampleRate = sampleRate
        let tapChannels = capture.format.channels
        guard AudioDeviceCreateIOProcIDWithBlock(&ioProc, aggregateID, nil, { now, input, _, output, _ in
            let inputBuffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            let outputBuffers = UnsafeMutableAudioBufferListPointer(output)
            // The fader or the pan may have moved while the engine waited.
            // Sliding from where they were would play the wrong level, or a
            // moment of an app that was muted meanwhile.
            if io.beginCallback() {
                limiterBox.reset()
                appliedGain.reset()
                balance.reset()
                inserts.reset()
            }
            // Never drain the previous format's lookahead into a new clock
            // or reinterpret a changed stream as the old Float32 layout.
            guard configuration.canRender else {
                MixerRender.silence(outputBuffers)
                limiterBox.reset()
                appliedGain.reset()
                balance.reset()
                inserts.reset()
                return
            }
            // The output clock keeps moving through a short or missing tap
            // buffer. Advance the delay over its silence too, or buffered
            // audio is cut off and then replayed late on the next callback.
            defer { limiterBox.process(outputBuffers, release: release.value) }
            guard let tapIndex = MixerRender.tapBufferIndex(in: inputBuffers,
                                                            tapChannels: tapChannels) else {
                // No samples to put in the buffer is not a reason to leave it:
                // whatever the HAL left there plays otherwise.
                MixerRender.silence(outputBuffers)
                appliedGain.reset()
                balance.reset()
                inserts.reset()
                return
            }
            let gain = box.value * outputLevel.value
                * ramp.next(toward: compensation.value, hostTime: now.pointee.mHostTime)
            // `render` silences whatever it does not fill, so every path from
            // here on leaves the output written.
            // With effects in place the fader comes after them: see `MixerInserts`.
            let stage = inserts.load()
            let frames = MixerRender.render(source: inputBuffers[tapIndex],
                                            into: outputBuffers,
                                            gain: MixerInserts.renderGain(gain, stage: stage),
                                            rampingFrom: appliedGain)
            // Draining delayed audio alone must not hide a stalled capture
            // from the engine's recovery check.
            guard frames > 0 else {
                appliedGain.reset()
                balance.reset()
                inserts.reset()
                return
            }
            // What the app plays, before the fader or a mute. Looked for only
            // until it is found.
            if heardSound.value == 0, MixerRender.containsSignal(inputBuffers[tapIndex], frames: frames) {
                heardSound.value = 1
            }
            inserts.process(stage, outputBuffers, frames: frames, gain: gain)
            // After the fader, before the limiter that runs on the way out.
            balance.apply(to: outputBuffers, frames: frames)
            // What a desk's channel meter shows: after effects, fader and pan.
            probe.measure(outputBuffers, frames: frames)
            // An echo or a reverb outlasts its app, and is heard to its end.
            if stage != nil { io.noteEffects(outputBuffers, frames: frames) }
            cycles.increment()
        }) == noErr else {
            ioProc = nil
            stop()
            return nil
        }

        guard configuration.start() else {
            stop()
            return nil
        }
        levelWatch?.waitForFirstRead()

        guard AudioDeviceStart(aggregateID, ioProc) == noErr else {
            stop()
            return nil
        }
        // A silent app has nothing to be heard at full level, and its engine
        // only starts with its next sound.
        SoftwareOutputClaims.shared.claim(objects, once: { [io] in !io.isWaiting || !AppVolumeMixer.isPlaying(objects) })
        claimsObjects = true
    }

    /// A tap mutes its app only while somebody reads it. This reads it and
    /// plays nothing, with no output in the aggregate, so headphones or a
    /// monitor nobody else uses can go to sleep.
    private func startMuteReader() -> Bool {
        let description = CATapDescription(stereoMixdownOfProcesses: tappedObjects)
        description.muteBehavior = .mutedWhenTapped
        description.isPrivate = true
        guard AudioHardwareCreateProcessTap(description, &tapID) == noErr, tapID != 0 else { return false }
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "RyzenStatus Mixer",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: description.uuid.uuidString]],
            kAudioAggregateDeviceTapAutoStartKey: true,
        ]
        guard AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID) == noErr,
              aggregateID != 0 else { return false }
        guard AudioDeviceCreateIOProcIDWithBlock(&ioProc, aggregateID, nil, { [cycleBox, io] _, input, _, _, _ in
            guard input.pointee.mNumberBuffers > 0, input.pointee.mBuffers.mData != nil,
                  input.pointee.mBuffers.mDataByteSize > 0 else { return }
            _ = io.beginCallback()
            cycleBox.increment()
        }) == noErr, let ioProc, AudioDeviceStart(aggregateID, ioProc) == noErr else { return false }
        // The engine it takes over from is let go right after this. One that
        // reads nothing would hand a muted app back to the speakers.
        let limit = ProcessInfo.processInfo.systemUptime + SoftwareOutputClaims.firstBlockLimit
        while io.isWaiting, AppVolumeMixer.isPlaying(tappedObjects) {
            guard ProcessInfo.processInfo.systemUptime < limit else { return false }
            usleep(5_000)
        }
        SoftwareOutputClaims.shared.claim(tappedObjects)
        claimsObjects = true
        return true
    }

    func refreshLevelCompensation(immediately: Bool) {
        levelWatch?.refresh(immediately: immediately)
        configuration?.refresh(immediately: immediately)
    }

    func rest(onFailure: @escaping () -> Void) {
        guard let ioProc, aggregateID != 0 else { return }
        let aggregateID = self.aggregateID
        let objects = tappedObjects
        io.rest(unless: { AppVolumeMixer.isPlaying(objects) },
                stop: { AudioDeviceStop(aggregateID, ioProc) },
                start: { AudioDeviceStart(aggregateID, ioProc) == noErr },
                onFailure: onFailure)
    }

    /// Where the new rate is read, away from whatever thread the answer
    /// arrived on. Serial, so two changes in a row cannot land out of order.
    fileprivate static let rateQueue = DispatchQueue(label: "com.ryzenstatus.utils.mixer.rate",
                                                 qos: .userInitiated)
    /// How many teardowns may sit in the HAL at once. Operations past the
    /// bound wait in the queue holding no thread, so however often a wedged
    /// HAL parks a destroy, the shared pool loses at most this many workers.
    private static let maximumConcurrentTeardowns = 4
    /// A broken HAL path can park inside teardown — `AudioHardwareDestroyProcessTap`
    /// on a wedged tap is the one that does it. Serialized, that one call left
    /// every later engine's aggregate and tap alive behind it, for as long as
    /// the app ran. Overlapping them lets the rest through, under the bound
    /// above so the parked ones cannot take the thread pool with them.
    static let teardownQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.ryzenstatus.utils.mixer.teardown"
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = maximumConcurrentTeardowns
        return queue
    }()

    fileprivate static func nominalSampleRateAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                   mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private struct Capture {
        let id: AudioObjectID
        let description: CATapDescription
        let format: MixerTapFormat
        let source: MixerTapConfiguration.Source?
    }

    private static func createTap(objects: [AudioObjectID], outputDeviceUID: String) -> Capture? {
        let source = deviceStreamSource(objects: objects, outputDeviceUID: outputDeviceUID)
        if let source,
           let capture = createTap(CATapDescription(processes: objects, deviceUID: outputDeviceUID, stream: 0),
                                   source: source) {
            return capture
        }
        return createTap(CATapDescription(stereoMixdownOfProcesses: objects), source: nil)
    }

    private static func createTap(_ description: CATapDescription,
                                  source: MixerTapConfiguration.Source?) -> Capture? {
        description.muteBehavior = .mutedWhenTapped
        description.isPrivate = true
        var tap = AudioObjectID(0)
        guard AudioHardwareCreateProcessTap(description, &tap) == noErr, tap != 0 else { return nil }
        var asbd = AudioStreamBasicDescription()
        guard AppVolumeMixer.read(tap, kAudioTapPropertyFormat, &asbd),
              let format = MixerTapFormat(asbd),
              source == nil || format == source?.format else {
            AudioHardwareDestroyProcessTap(tap)
            return nil
        }
        return Capture(id: tap, description: description, format: format, source: source)
    }

    private static func deviceStreamSource(objects: [AudioObjectID], outputDeviceUID: String)
        -> MixerTapConfiguration.Source? {
        guard let device = AppVolumeMixer.deviceID(forUID: outputDeviceUID) else { return nil }
        let streams = AppVolumeMixer.outputStreams(device)
        guard streams.count == 1, let stream = streams.first else { return nil }
        var asbd = AudioStreamBasicDescription()
        var startingChannel: UInt32 = 0
        guard AppVolumeMixer.read(stream, kAudioStreamPropertyVirtualFormat, &asbd),
              AppVolumeMixer.read(stream, kAudioStreamPropertyStartingChannel, &startingChannel),
              let format = MixerTapFormat(asbd) else { return nil }
        let devices = objects.map {
            AppVolumeMixer.objectList($0, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput)
        }
        guard MixerTapFormat.usesDeviceStream(processDevices: devices, outputDevice: device,
                                              streamCount: streams.count, startingChannel: startingChannel,
                                              format: format) else { return nil }
        return MixerTapConfiguration.Source(device: device, stream: stream, format: format)
    }

    static func nominalSampleRate(of deviceID: AudioObjectID) -> Double? {
        var sampleRate: Float64 = 0
        guard AppVolumeMixer.read(deviceID, kAudioDevicePropertyNominalSampleRate, &sampleRate),
              sampleRate.isFinite, sampleRate > 0 else { return nil }
        return sampleRate
    }

    static func outputFormats(of deviceID: AudioObjectID) -> [AudioObjectID: MixerTapFormat]? {
        let streams = AppVolumeMixer.outputStreams(deviceID)
        guard !streams.isEmpty else { return nil }
        var formats: [AudioObjectID: MixerTapFormat] = [:]
        for stream in streams {
            var asbd = AudioStreamBasicDescription()
            guard AppVolumeMixer.read(stream, kAudioStreamPropertyVirtualFormat, &asbd),
                  let format = MixerTapFormat(asbd, allowNonInterleaved: true) else { return nil }
            formats[stream] = format
        }
        return formats
    }

    func stop() {
        let tapID = self.tapID
        let aggregateID = self.aggregateID
        let ioProc = self.ioProc
        guard tapID != 0 || aggregateID != 0 || ioProc != nil else {
            return
        }

        self.tapID = 0
        self.aggregateID = 0
        self.ioProc = nil
        configuration?.stop()
        configuration = nil
        levelWatch?.stop()
        levelWatch = nil

        // `mutedWhenTapped` only suppresses the original output while the tap
        // is being read. Stop that read before returning so audio is handed
        // back immediately; the cleanup calls after it may wait on a broken
        // HAL path and therefore run away from the main thread.
        // An output this app lowers takes the app back first, or it would be
        // heard at full level in between.
        io.markStopped()
        let handedBack = SoftwareOutputClaims.shared.release(claimsObjects ? tappedObjects : []) {
            if let ioProc, aggregateID != 0 {
                AudioDeviceStop(aggregateID, ioProc)
            }
        }
        claimsObjects = false

        Self.teardownQueue.addOperation { [io] in
            _ = handedBack.wait(timeout: .now() + 2)
            io.finish()
            if let ioProc, aggregateID != 0 {
                AudioDeviceDestroyIOProcID(aggregateID, ioProc)
            }
            if aggregateID != 0 {
                AudioHardwareDestroyAggregateDevice(aggregateID)
            }
            if tapID != 0 {
                AudioHardwareDestroyProcessTap(tapID)
            }
        }
    }

    deinit { stop() }
}

/// An audio path that taps an application and feeds its audio into AirPlayRouteManager for streaming to AirPlay.
@available(macOS 14.4, *)
final class AirPlayGainEngine: GainEngine {
    let tappedObjects: [AudioObjectID]
    let outputDeviceUID: String
    let clockDeviceUID: String?
    private let appID: String

    private final class AtomicCycleBox {
        private var bits: Int64 = 0
        var value: UInt64 { UInt64(bitPattern: OSAtomicAdd64Barrier(0, &bits)) }
        func increment() { _ = OSAtomicIncrement64Barrier(&bits) }
    }

    private let gainBox: AtomicFloatBox
    /// Gives back what the tap took from the app's output, as on a device engine.
    private let compensationBox: AtomicFloatBox
    private let cycleBox = AtomicCycleBox()
    var renderCycles: UInt64 { cycleBox.value }
    private var levelWatch: LevelCompensationWatch?
    let io = MixerTapIO()
    var silence: MixerRoutingSupport.EngineSilence?

    var gain: Float {
        get { gainBox.value }
        set { gainBox.value = min(max(newValue, 0), Float(AppVolumeMixer.maxVolume)) }
    }

    /// Whether the outputs this app gives a level to leave the app to this engine.
    private var claimsObjects = false
    private var tapID: AudioObjectID = 0
    private var aggregateID: AudioObjectID = 0
    private var ioProc: AudioDeviceIOProcID?
    private let ringBuffer: AudioRingBuffer
    /// This engine's own lane in the AirPlay mix; ended once, by this engine.
    private var registration: AirPlayStreamRegistration?
    /// The ring, retained for the sample-rate listener while it is installed.
    private var rateListenerClient: UnsafeMutableRawPointer?

    init?(appID: String, objects: [AudioObjectID], gain: Float, clockDeviceUID: String) {
        self.appID = appID
        self.tappedObjects = objects
        self.outputDeviceUID = AirPlayRouteManager.airPlaySentinelUID
        self.clockDeviceUID = clockDeviceUID
        self.gainBox = AtomicFloatBox(gain)
        self.compensationBox = AtomicFloatBox(1)

        let description = CATapDescription(stereoMixdownOfProcesses: objects)
        description.muteBehavior = .mutedWhenTapped
        description.isPrivate = true
        guard AudioHardwareCreateProcessTap(description, &tapID) == noErr, tapID != 0 else {
            return nil
        }
        // Started before the aggregate, so its first read runs while the
        // aggregate is built.
        let compensation = compensationBox
        levelWatch = LevelCompensationWatch.started(objects: objects) { compensation.value = $0 }

        let aggregate: [String: Any] = [
            // A fixed name, listed in MicMuteSupport.ownDeviceNames, so no
            // device list ever offers this private aggregate as an output.
            kAudioAggregateDeviceNameKey: "RyzenStatus AirPlay",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: clockDeviceUID,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: clockDeviceUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]],
            kAudioAggregateDeviceTapAutoStartKey: true,
        ]
        guard AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID) == noErr,
              aggregateID != 0 else {
            // Not fully initialized yet, so no deinit follows: clean up here.
            levelWatch?.stop()
            AudioHardwareDestroyProcessTap(tapID)
            return nil
        }

        let tapChannels = Self.tapChannels(of: tapID)
        let sampleRate = Self.nominalSampleRate(of: aggregateID)
        self.ringBuffer = AudioRingBuffer(sampleRate: sampleRate)
        let ring = self.ringBuffer
        let box = self.gainBox
        let ramp = TapLevelRamp()
        let cycles = self.cycleBox
        let io = self.io

        guard AudioDeviceCreateIOProcIDWithBlock(&ioProc, aggregateID, nil, { now, input, _, output, _ in
            // Nothing here carries over from one block to the next, so the
            // first one after a silence needs no reset.
            _ = io.beginCallback()
            let inputBuffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            let outputBuffers = UnsafeMutableAudioBufferListPointer(output)

            MixerRender.silence(outputBuffers)

            guard let tapIndex = MixerRender.tapBufferIndex(in: inputBuffers, tapChannels: tapChannels),
                  let data = inputBuffers[tapIndex].mData?.assumingMemoryBound(to: Float.self) else {
                return
            }

            let channels = Int(inputBuffers[tapIndex].mNumberChannels)
            let frames = MixerRender.frames(bytes: inputBuffers[tapIndex].mDataByteSize,
                                            channels: inputBuffers[tapIndex].mNumberChannels)
            guard frames > 0 else { return }
            cycles.increment()

            let currentGain = box.value * ramp.next(toward: compensation.value, hostTime: now.pointee.mHostTime)
            if currentGain > 0.0001 {
                // The buffer's own layout: the lone buffer the tap index
                // falls back to may not have the tap's two channels.
                ring.write(frames: data, frameCount: frames, channels: channels, gain: currentGain)
            }
        }) == noErr else {
            // Fully initialized from here, so deinit calls stop() again; one
            // stop() tears down once and leaves nothing for the second.
            ioProc = nil
            stop()
            return nil
        }

        // The rate listener is installed only once there is something to
        // keep current, so the failure paths above have nothing of it to
        // undo. The level watch started before the aggregate and they stop it.
        startWatchingSampleRate()
        levelWatch?.waitForFirstRead()

        guard AudioDeviceStart(aggregateID, ioProc) == noErr,
              let registration = AirPlayRouteManager.shared.addAudioStream(appID: appID, buffer: ringBuffer) else {
            stop()
            return nil
        }
        self.registration = registration
        // A silent app has nothing to be heard at full level, and its engine
        // only starts with its next sound.
        SoftwareOutputClaims.shared.claim(objects, once: { [io] in !io.isWaiting || !AppVolumeMixer.isPlaying(objects) })
        claimsObjects = true
    }

    func refreshLevelCompensation(immediately: Bool) { levelWatch?.refresh(immediately: immediately) }

    func rest(onFailure: @escaping () -> Void) {
        guard let ioProc, aggregateID != 0 else { return }
        let aggregateID = self.aggregateID
        let objects = tappedObjects
        io.rest(unless: { AppVolumeMixer.isPlaying(objects) },
                stop: { AudioDeviceStop(aggregateID, ioProc) },
                start: { AudioDeviceStart(aggregateID, ioProc) == noErr },
                onFailure: onFailure)
    }

    /// Keeps the ring's rate current when the clock device renegotiates it
    /// under the running tap, the same way the device engines follow it for
    /// their limiter. A stale rate would play the app at the wrong speed.
    private func startWatchingSampleRate() {
        var address = TapGainEngine.nominalSampleRateAddress()
        let client = Unmanaged.passRetained(ringBuffer).toOpaque()
        guard AudioObjectAddPropertyListener(aggregateID, &address,
                                             Self.sampleRateListener, client) == noErr else {
            Unmanaged<AudioRingBuffer>.fromOpaque(client).release()
            return
        }
        rateListenerClient = client
    }

    private static let sampleRateListener: AudioObjectPropertyListenerProc = { deviceID, _, _, client in
        guard let client else { return noErr }
        let ring = Unmanaged<AudioRingBuffer>.fromOpaque(client).takeUnretainedValue()
        TapGainEngine.rateQueue.async {
            ring.sampleRate = nominalSampleRate(of: deviceID)
        }
        return noErr
    }

    func stop() {
        registration?.end()
        registration = nil
        let aggregate = aggregateID
        let tap = tapID
        let proc = ioProc
        let listenerClient = rateListenerClient
        self.aggregateID = 0
        self.tapID = 0
        self.ioProc = nil
        rateListenerClient = nil
        levelWatch?.stop()
        levelWatch = nil

        io.markStopped()
        let handedBack = SoftwareOutputClaims.shared.release(claimsObjects ? tappedObjects : []) {
            if let proc, aggregate != 0 {
                AudioDeviceStop(aggregate, proc)
            }
        }
        claimsObjects = false

        // The same bounded queue as the device engines: a teardown parked in a
        // wedged HAL must not take the shared thread pool with it.
        TapGainEngine.teardownQueue.addOperation { [io] in
            _ = handedBack.wait(timeout: .now() + 2)
            io.finish()
            if let listenerClient {
                var mayRelease = aggregate == 0
                if aggregate != 0 {
                    var address = TapGainEngine.nominalSampleRateAddress()
                    mayRelease = AudioObjectRemovePropertyListener(
                        aggregate, &address, Self.sampleRateListener, listenerClient) == noErr
                }
                // A late callback is safer than reading a released ring.
                if mayRelease {
                    Unmanaged<AudioRingBuffer>.fromOpaque(listenerClient).release()
                }
            }
            if let proc, aggregate != 0 {
                AudioDeviceDestroyIOProcID(aggregate, proc)
            }
            if aggregate != 0 {
                AudioHardwareDestroyAggregateDevice(aggregate)
            }
            if tap != 0 {
                AudioHardwareDestroyProcessTap(tap)
            }
        }
    }

    deinit { stop() }

    private static func tapChannels(of tapID: AudioObjectID) -> Int {
        var format = AudioStreamBasicDescription()
        guard AppVolumeMixer.read(tapID, kAudioTapPropertyFormat, &format),
              format.mChannelsPerFrame > 0 else { return 2 }
        return Int(format.mChannelsPerFrame)
    }

    private static func nominalSampleRate(of deviceID: AudioObjectID) -> Double {
        var rate: Double = 44_100
        _ = AppVolumeMixer.read(deviceID, kAudioDevicePropertyNominalSampleRate, &rate)
        return rate > 0 ? rate : 44_100
    }
}
