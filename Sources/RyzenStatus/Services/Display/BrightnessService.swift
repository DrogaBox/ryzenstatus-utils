// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import CoreAudio
import IOKit.graphics
import ObjectiveC.runtime
import os

/// One display the brightness feature can talk to.
struct BrightnessDisplay: Identifiable, Equatable {
    enum Method: Equatable {
        /// The system brightness pipeline: the built-in panel and Apple
        /// external displays.
        case system
        /// DDC/CI over the display's own I2C channel (regular external
        /// monitors).
        case ddc
        /// Gamma-curve dimming for displays whose connection carries no DDC
        /// (HDMI conversions, TVs): the slider darkens the picture itself.
        case software
    }

    /// The speakers built into a monitor, once its channel has answered the
    /// audio controls. Nil for the built-in panel and for every monitor with
    /// no speakers of its own, which is most of them.
    typealias Audio = BrightnessSupport.MonitorSpeakerOutput

    let id: CGDirectDisplayID
    let name: String
    var nameKey: String?
    var customName: String?
    var label: String { customName ?? name }
    let isBuiltIn: Bool
    /// Nil while the display is off, or when it can be switched but does not
    /// expose a brightness route of its own.
    var method: Method?
    var isActive: Bool
    /// 0...1 for the UI slider.
    var brightness: Double
    /// False when the monitor never answered a brightness read: the slider
    /// still works (writes go through), it just starts from the last value
    /// applied here instead of the monitor's own.
    let readable: Bool
    /// Manual dimming choices need a stable display-and-connection key.
    var canChooseDimming = false
    /// A DisplayLink monitor or dummy screen. It cannot be switched off here.
    var isVirtual = false
    /// Captured before this display is disabled, while its identity is still
    /// available. A reused display number must not transfer recovery ownership.
    var restorationFingerprint: String? = nil
    /// The monitor's speakers, once its channel has been asked about them.
    var audio: Audio? = nil
    /// 0...1, for a monitor on a Radeon that answered its contrast control.
    var contrast: Double? = nil
}

/// Brightness sliders for every display, built-in and external. The built-in
/// panel and Apple displays go through the system brightness pipeline; other
/// external monitors are driven over DDC/CI, the same protocol their own
/// buttons use, addressed per display through its I2C service.
///
/// Turning display control off removes its screen observer and brightness routes.
/// An accepted speaker unmute finishes verification on its original connection.
/// Pending restores keep wake and lid observation until they succeed.
/// Keyboard light state is read while Quick toggles shows it or when one of
/// its global shortcuts is pressed.
/// While display control is on, the service observes screen changes, unlock
/// and sleep/wake events, with no standing timers. Everything else
/// happens when a slider moves, a panel opens or the Mac wakes. All I2C work
/// runs on a serial queue with the pacing displays need, and slider drags
/// coalesce to the newest value per display.
final class BrightnessService: ObservableObject {
    static let shared = BrightnessService()
    static let sharedKeyboardLightBridge = KeyboardLightBridge()
    static var keyboardLightIsSupported: Bool { sharedKeyboardLightBridge != nil }

    /// Field diagnosis channel: external display trouble is invisible from
    /// here, so the display pipeline narrates its decisions to the unified
    /// log, where a user can collect them with one `log show` command after
    /// something goes wrong.
    static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "ryzenstatus",
                                    category: "display")

    @Published var displays: [BrightnessDisplay] = [] {
        didSet {
            guard displays.map(SpeakerRoute.init) != oldValue.map(SpeakerRoute.init) else { return }
            AppVolumeMixer.shared.refreshMonitorOutput()
        }
    }

    /// The displays that currently put a picture in front of a person, as the
    /// last rebuild found them. The panel decides from this snapshot instead
    /// of asking the display server itself: `canToggleDisplay` is read from a
    /// SwiftUI body, and a body is laid out again from inside the display
    /// reconfiguration this app drives on the main thread, where a question
    /// for the display server is one the same thread is already busy
    /// answering.
    @Published var drawableDisplays = Set<CGDirectDisplayID>()
    @Published var pendingDisplayIDs = Set<CGDirectDisplayID>()
    /// Displays a person has told this app to dim in software. A channel that
    /// accepts writes and answers no reads is indistinguishable on the bus
    /// from one that swallows them, so the only witness is someone watching
    /// the panel.
    @Published var softwareDimmingPreferred = Set<CGDirectDisplayID>()
    @Published var extendedDimmingPreferred = Set<CGDirectDisplayID>()
    @Published var displayControlFailure: DisplayControlFailure?
    @Published var brightnessOSDSupported = false
    @Published var keyboardLightEnabled: Bool?
    @Published var displayBrightnessShortcutRegistrationFailed = false
    @Published var keyboardBrightnessShortcutRegistrationFailed = false

    enum DisplayControlFailure: Equatable {
        case unavailable
        case lastActive
        case failed
        case closedLid
    }

    /// What a monitor's speakers accept, once its channel has been asked.
    struct AudioRoute {
        let path: String
        let fingerprint: String
        let service: CFTypeRef
        let registryEntryID: UInt64?
        let chipAddress: UInt32
        let hasNativeMute: Bool
        let unmutesLeavingZero: Bool
        /// The monitor takes volume writes and never answers a reading, so
        /// the level is the one this app last wrote.
        var blind = false
        var muteVersion: UInt16? = nil

        var sliderEndpoint: SpeakerSliderFeedback.Endpoint {
            let id = registryEntryID == 0 ? nil : registryEntryID
            return .init(registryEntryID: id, fallbackService: id == nil ? service : nil, chipAddress: chipAddress)
        }
    }

    struct Route {
        var method: BrightnessDisplay.Method
        var service: CFTypeRef?
        var maximum: UInt16
        var ddcReadable = false
        var ddcPathKey: String?
        var extendedDimming = false
        var lastDDCValue: UInt16?
        var chipAddress: UInt32
        var contrastMaximum: UInt16?
    }

    var deferredRestoration = BrightnessSupport.DeferredDisplayRestoration()
    var lidNotificationPort: IONotificationPortRef?
    var lidNotification: io_object_t = 0
    var screenObserver: NSObjectProtocol?
    var screenUnlockObserver: NSObjectProtocol?
    var rebuildDebounce: DispatchWorkItem?
    var wakeObservers: [NSObjectProtocol] = []
    var wakeRebuild: DispatchWorkItem?
    /// Sleep and the wake settle window can temporarily report no displays.
    /// Main thread only; that gap must never be treated as an unplug.
    var displayPowerIsSuspended = false
    /// How long displays are given to finish coming back before they are
    /// spoken to again. A monitor still bringing its connection up answers
    /// nothing, and taking that silence at face value would move it off the
    /// protocol its own buttons use.
    static let wakeSettleDelay: TimeInterval = 3
    /// Media-key tap, alive while pointer routing, the optional overlay or a
    /// finer key step is on and Accessibility is granted. Its mask covers
    /// system-defined events only, so ordinary typing never touches it.
    var keyTap: CFMachPort?
    var keyTapSource: CFRunLoopSource?
    var keyOwnership = BrightnessSupport.BrightnessKeyOwnership()
    /// Directions whose media-key down was actually consumed. Modifier
    /// eligibility alone cannot pair events across route or visibility changes.
    var swallowedMediaKeys = Set<Bool>()
    /// Second tap for keyboards that send brightness as an ordinary key
    /// press instead of a media key. Every keystroke in the session passes
    /// through it, so it runs on its own thread: the window server waits for
    /// a tap to answer, and waiting on the main run loop is what made typing
    /// stutter once already.
    let keyThreadLock = NSLock()
    var functionKeyTap: CFMachPort?
    var functionKeyRunLoop: CFRunLoop?
    var functionKeyThread: Thread?
    var shouldStopFunctionKeyThread = false
    var pendingFunctionKeyRestart = false
    /// Whether F14 and F15 still mean brightness for the system. Sampled when
    /// the tap goes up, never from the tap thread.
    var functionKeysAdjustBrightness = true
    /// Whether the app's own overlay stands in for the system's, sampled with
    /// the tap so the tap thread never reads published state.
    var overlayReplacesNativeOSD = false
    /// Where a plain key press lands, sampled the same way: the display under
    /// the pointer, or the one the system's own keys move.
    var functionKeysFollowPointer = false
    var functionKeySystemTarget: CGDirectDisplayID?
    /// The chosen key step, sampled the same way, for the presses this app
    /// sends on to the system as its own quarter steps.
    var functionKeyStep = BrightnessSupport.KeyStep.standard
    /// Codes whose press this app consumed, so the matching release is
    /// consumed as well and the system never sees half a key.
    var swallowedKeyCodes = Set<Int>()
    /// Serializes every I2C transaction and rebuild; DDC displays drop
    /// commands that interleave.
    let workQueue = DispatchQueue(label: "com.ryzenstatus.utils.brightness", qos: .userInitiated)
    let stateLock = NSLock()
    var routes: [CGDirectDisplayID: Route] = [:]
    var pendingLevels: [CGDirectDisplayID: PendingWrite] = [:]
    /// The newest contrast asked of each display, until it is written.
    var pendingContrast: [CGDirectDisplayID: Double] = [:]
    var audioRoutes: [CGDirectDisplayID: AudioRoute] = [:]
    var audioLifetime: UInt64 = 0
    var disabledSpeakerLifetime: UInt64?
    var speakerLevelRevisions: [String: UInt64] = [:]
    var speakerSliderIntents: [String: SpeakerSliderFeedback.Request] = [:]
    /// Includes real external displays that have no controllable row in the panel.
    var audioDisplayNames: [(id: UInt32, name: String)] = []
    /// Only the DDC queue touches these records. The path includes the display
    /// fingerprint and I/O location. A new registry endpoint on the same port
    /// must prove its own zero readback.
    var confirmedZeroUnmutes: [String: (entryID: UInt64, chip: UInt32)] = [:]
    /// Connections whose MCCS mute control reports muted after an accepted
    /// unmute while the volume itself verified. Such firmware exposes a
    /// read-only (or stuck) 0x8D, so the speakers are driven by volume alone.
    var ignoredNativeMutes: [String: (entryID: UInt64, chip: UInt32)] = [:]
    /// Connections whose 0x8D has been observed unmuted. A later failed unmute
    /// on such a connection is a real failure, never a read-only 0x8D.
    var observedNativeUnmutes: [String: (entryID: UInt64, chip: UInt32)] = [:]
    /// The level and unmute are separate DDC writes. A newer slider request
    /// inherits the unfinished unmute only on this physical connection.
    var pendingSpeakerUnmutes: [String: UInt64] = [:]
    /// Work queue only. The level a monitor that cannot be read had before
    /// this app muted it by zeroing its volume, per connection path.
    var blindMuteLevels: [String: UInt16] = [:]
    /// Main-thread queue. One DDC transaction at a time shares workQueue with brightness.
    var pendingAudio: [PendingAudio] = []
    var audioWriteInFlight = false
    /// Whether the last completed scan asked the monitors about their
    /// speakers. The routes cannot answer this on their own: a desk where no
    /// monitor has speakers looks exactly like a scan that never asked, and
    /// taking one for the other would rescan on every preference read.
    var scannedAudio = false
    /// The speaker setting a forced scan has already been queued for, until a
    /// scan completes. Without it every preference sync during that scan
    /// forced another, which superseded the one in flight, so none finished
    /// and the monitors were read over and over at launch. Under stateLock.
    var audioScanQueued: Bool?
    /// Remembered write-only brightness paths rechecked since the last wake
    /// or display change. A truly write-only path should not delay every scan. Touched only on the work queue.
    var recheckedWriteOnlyPaths = Set<String>()
    /// Paths whose luminance or speaker control answered since launch. The
    /// speaker prefix gives each control its own retry budget. Touched only on the work queue.
    var ddcRepliedPaths = Set<String>()
    /// Retries spent per path since the last wake or display change. Touched
    /// only on the work queue.
    var ddcRetryAttempts: [String: Int] = [:]
    var serviceDiscoveryRetries = BrightnessSupport.ServiceDiscoveryRetries()
    /// Monitors on a Radeon that did not answer, and the ones that answered
    /// but not about contrast. They are not asked again until a wake, a
    /// display change or the option being switched. Work queue only.
    var silentMonitors = Set<String>()
    var monitorsWithoutContrast = Set<String>()
    /// Only published scans change system-route retry state. Main thread only.
    var systemRouteRechecks = BrightnessSupport.SystemRouteRechecks()
    /// The scan waiting to read a failed monitor again. Main thread only.
    var ddcRetry: DispatchWorkItem?
    /// Uptime of the last rescan a volume key started. Main thread only.
    var lastVolumeKeyRescan: TimeInterval?
    /// The key tap uses the observer's snapshot. Its HAL checks run off the main loop.
    let audioOutputQueue = DispatchQueue(label: "com.ryzenstatus.utils.display-audio")
    var audioOutputGeneration = 0
    var selectedAudioOutput: (id: AudioObjectID, monitorName: String?, uid: String?)?
    var audioOutputListener: AudioObjectPropertyListenerBlock?
    var writeSequence: UInt64 = 0
    /// Keeps fast system-key repeats based on the newest requested value while
    /// DisplayServices is still applying the previous asynchronous write.
    var systemWritesInFlight = Set<CGDirectDisplayID>()
    /// Steps that arrived while the monitor behind a display was being read,
    /// waiting to be added to the step that read commits. An entry existing at
    /// all means a read is in flight for that display. Main thread only, like
    /// the key presses that fill it.
    var ddcPendingSteps: [CGDirectDisplayID: (request: UUID, delta: Double)] = [:]
    var drainScheduled = false
    var lastApplied: [CGDirectDisplayID: RememberedLevel] = [:]
    /// When each display's remembered level was last known to match the
    /// monitor, so a step can tell a value it just wrote from one that has
    /// been sitting around while the monitor moved on without it.
    var levelKnownAt: [CGDirectDisplayID: Date] = [:]
    /// How long a remembered level is taken at face value. Long enough that
    /// holding a key steps smoothly off the running value, short enough that
    /// the first press after a pause asks the monitor where it actually is.
    static let levelTrustWindow: TimeInterval = 3
    /// When the previous DDC command to each display finished, so the next
    /// one keeps the standard's spacing. Touched only on the work queue.
    var ddcCommandEnds: [CGDirectDisplayID: UInt64] = [:]
    /// The unmodified gamma curve of each software-dimmed display, captured
    /// before the first change so restoring is exact. Touched only on the
    /// work queue.
    var gammaBaselines: [CGDirectDisplayID: GammaTable] = [:]
    /// How many untouched curves are worth keeping for displays that are not
    /// attached right now. A curve is a few kilobytes and keeping it is what
    /// makes a reconnection safe, so the cap only exists so a long session
    /// full of different monitors cannot grow without bound.
    static let rememberedGammaBaselines = 16
    /// Displays whose picture is currently scaled by this app. While a display
    /// is in here its live curve is ours, not its own, so it is never read
    /// back as a baseline. Touched only on the work queue.
    var dimmedDisplays = Set<CGDirectDisplayID>()
    var knownTopology = Set<CGDirectDisplayID>()
    var knownActiveTopology = Set<CGDirectDisplayID>()
    var knownMirrorSources: [CGDirectDisplayID: CGDirectDisplayID] = [:]
    /// Main thread only, like `NSScreen` it is read from.
    var builtInScreenName: String?
    /// Keep a managed display's latest identified monitor across connection
    /// gaps, when CoreGraphics may answer zeroes or all ones for its display number.
    var knownDisplayFingerprints: [CGDirectDisplayID: String] = [:]
    /// Only displays disabled by this process are restored when the feature
    /// is switched off. A display another app disabled is never changed
    /// without a direct click from the user.
    var managedDisabledIDs = Set<CGDirectDisplayID>()
    /// A disabled display leaves even CoreGraphics' online list. Keep its
    /// last row for that monitor until an enable succeeds, so a transient active
    /// reading during sleep or an input change cannot take its button away.
    var managedDisabledDisplays: [CGDirectDisplayID: BrightnessDisplay] = [:]
    var running = false
    /// Permission reset removes only the two Accessibility event taps. The
    /// display routes, disabled-display journal and gamma state stay live so
    /// revoking permission cannot undo a user's current brightness setup.
    var inputTapsSuspended = false
    @Published var keyboardLightLevel: Float?
    var keyboardNoticeWork: DispatchWorkItem?
    /// A drag folds into one write of its newest value, like the display
    /// sliders. Non-nil means a write is already scheduled.
    var keyboardLevelWork: DispatchWorkItem?
    /// Set between the slider's begin and end events. Holds the level the
    /// light was at before the drag, which is what the switch brings back
    /// when the drag ends at 0 (nil inside when it started off).
    var keyboardDragStart: Float??
    var lastKeyboardLightLevel: Float = BrightnessSupport.defaultKeyboardLightLevel
    let displayBrightnessDecreaseHotkey = QuickToolHotkey(id: 59)
    let displayBrightnessIncreaseHotkey = QuickToolHotkey(id: 60)
    let keyboardBrightnessDecreaseHotkey = QuickToolHotkey(id: 57)
    let keyboardBrightnessIncreaseHotkey = QuickToolHotkey(id: 58)
    /// Stale rebuilds (an unplug mid-scan) must not overwrite fresh state.
    var rebuildGeneration = 0
    /// The topology a queued or running rebuild already covers. Opening the
    /// panel must not put the same slow monitor probe behind itself again.
    var rebuildingTopology: BrightnessSupport.DisplayTopology?

    private init() {
        SessionActivity.shared.onChange { [weak self] _ in self?.syncKeyTap() }
        displayBrightnessDecreaseHotkey.onPress = { [weak self] in
            self?.stepDisplayBrightness(delta: -BrightnessSupport.brightnessKeyStep)
        }
        displayBrightnessIncreaseHotkey.onPress = { [weak self] in
            self?.stepDisplayBrightness(delta: BrightnessSupport.brightnessKeyStep)
        }
        keyboardBrightnessDecreaseHotkey.onPress = { [weak self] in
            self?.stepKeyboardLight(direction: -1)
        }
        keyboardBrightnessIncreaseHotkey.onPress = { [weak self] in
            self?.stepKeyboardLight(direction: 1)
        }
    }

    /// Longer than a look at two monitors that do not answer takes.
    static let quitWait: TimeInterval = 4

    /// Launch creates the service for recovery only when the saved list contains
    /// a valid display ID, even if display controls are no longer installed.
    static var hasDisplaysToRestore: Bool {
        BrightnessSupport.hasDisplaysToRestore(
            stored: UserDefaults.standard.array(forKey: DefaultsKey.displaysSwitchedOff) as? [Int])
    }

    /// Whether this Mac's monitors are reached through a Radeon's framebuffers,
    /// which takes an option that is off until someone turns it on.
    static var offersMonitorControl: Bool { FramebufferDDC.isOffered }

    static var controlsMonitors: Bool {
        UserDefaults.standard.bool(forKey: DefaultsKey.monitorControlEnabled)
    }


    /// The default output's address, shared by the listener and its removal.
    static let defaultOutputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
}

// MARK: - Private symbol bridge

/// The brightness pipelines have no public API. Every symbol resolves once
/// through dlopen/dlsym and the feature degrades gracefully wherever one is
/// missing: no system brightness symbol means no built-in slider, no I2C
/// symbols mean no external sliders, never a crash.
/// Also used by `LidDisplayDimmer` to write the built-in panel directly by
/// ID while the lid is closed, when it is off `CGGetOnlineDisplayList`'s
/// active subset and this class's own display rows do not cover it.
enum BrightnessBridge {
    typealias GetBrightnessFn = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
    typealias SetBrightnessFn = @convention(c) (UInt32, Float) -> Int32
    typealias CreateInfoDictionaryFn = @convention(c) (UInt32) -> Unmanaged<CFDictionary>?
    typealias CreateWithServiceFn = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    typealias WriteI2CFn = @convention(c)
        (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn
    typealias ReadI2CFn = @convention(c)
        (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn

    private static let displayServicesHandle = dlopen(
        "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    private static let coreDisplayHandle = dlopen(
        "/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY)

    static let getBrightness: GetBrightnessFn? =
        symbol(displayServicesHandle, "DisplayServicesGetBrightness")
    static let setBrightness: SetBrightnessFn? =
        symbol(displayServicesHandle, "DisplayServicesSetBrightness")
    /// What the system's own brightness keys call. It takes a change, not a
    /// level: the reported level moves by that much at once and the
    /// backlight eases after it.
    static let setBrightnessSmooth: SetBrightnessFn? =
        symbol(displayServicesHandle, "DisplayServicesSetBrightnessSmooth")
    static let createInfoDictionary: CreateInfoDictionaryFn? =
        symbol(coreDisplayHandle, "CoreDisplay_DisplayCreateInfoDictionary")
    static let createWithService: CreateWithServiceFn? =
        symbol(coreDisplayHandle, "IOAVServiceCreateWithService")
    static let writeI2C: WriteI2CFn? =
        symbol(coreDisplayHandle, "IOAVServiceWriteI2C")
    static let readI2C: ReadI2CFn? =
        symbol(coreDisplayHandle, "IOAVServiceReadI2C")

    static var ddcAvailable: Bool {
        createWithService != nil && writeI2C != nil && readI2C != nil
    }

    private static func symbol<T>(_ handle: UnsafeMutableRawPointer?, _ name: String) -> T? {
        guard let handle, let pointer = dlsym(handle, name) else { return nil }
        return unsafeBitCast(pointer, to: T.self)
    }
}

/// Keyboard backlighting has no public setter. Resolve the system client and
/// its methods at runtime so unsupported hardware or a future removal simply
/// hides the control instead of affecting launch.
final class KeyboardLightBridge {
    private typealias CopyIDsFn = @convention(c) (NSObject, Selector) -> Unmanaged<AnyObject>?
    private typealias IsBuiltInFn = @convention(c) (NSObject, Selector, UInt64) -> ObjCBool
    private typealias GetBrightnessFn = @convention(c) (NSObject, Selector, UInt64) -> Float
    private typealias SetBrightnessFn = @convention(c)
        (NSObject, Selector, Float, Int32, Bool, UInt64) -> ObjCBool
    private typealias SuspendIdleDimmingFn = @convention(c)
        (NSObject, Selector, Bool, UInt64) -> ObjCBool

    private let client: NSObject
    private let keyboardID: UInt64
    private let getBrightness: GetBrightnessFn
    private let setBrightnessValue: SetBrightnessFn
    private let suspendIdleDimming: SuspendIdleDimmingFn
    private let getSelector = NSSelectorFromString("brightnessForKeyboard:")
    private let setSelector = NSSelectorFromString(
        "setBrightness:fadeSpeed:commit:forKeyboard:")
    private let suspendSelector = NSSelectorFromString("suspendIdleDimming:forKeyboard:")

    init?() {
        guard let framework = Bundle(
            path: "/System/Library/PrivateFrameworks/CoreBrightness.framework"),
              framework.load(),
              let clientClass = NSClassFromString("KeyboardBrightnessClient") as? NSObject.Type
        else { return nil }

        let client = clientClass.init()
        let copySelector = NSSelectorFromString("copyKeyboardBacklightIDs")
        let builtInSelector = NSSelectorFromString("isKeyboardBuiltIn:")
        guard let copyIDs: CopyIDsFn = Self.implementation(
            client, selector: copySelector, as: CopyIDsFn.self),
              let isBuiltIn: IsBuiltInFn = Self.implementation(
                client, selector: builtInSelector, as: IsBuiltInFn.self),
              let getBrightness: GetBrightnessFn = Self.implementation(
                client, selector: getSelector, as: GetBrightnessFn.self),
              let setBrightness: SetBrightnessFn = Self.implementation(
                client, selector: setSelector, as: SetBrightnessFn.self),
              let suspendIdleDimming: SuspendIdleDimmingFn = Self.implementation(
                client, selector: suspendSelector, as: SuspendIdleDimmingFn.self),
              let ids = copyIDs(client, copySelector)?.takeRetainedValue() as? [NSNumber],
              let keyboardID = ids.map(\.uint64Value).first(where: {
                  isBuiltIn(client, builtInSelector, $0).boolValue
              })
        else { return nil }

        self.client = client
        self.keyboardID = keyboardID
        self.getBrightness = getBrightness
        self.setBrightnessValue = setBrightness
        self.suspendIdleDimming = suspendIdleDimming
    }

    func brightness() -> Float {
        getBrightness(client, getSelector, keyboardID)
    }

    func setBrightness(_ value: Float) -> Bool {
        _ = suspendIdleDimming(client, suspendSelector, true, keyboardID)
        defer { _ = suspendIdleDimming(client, suspendSelector, false, keyboardID) }
        return setBrightnessValue(client, setSelector, min(max(value, 0), 1), 350,
                                  true, keyboardID).boolValue
    }

    private static func implementation<Function>(
        _ object: NSObject,
        selector: Selector,
        as type: Function.Type
    ) -> Function? {
        guard let cls = object_getClass(object),
              let method = class_getInstanceMethod(cls, selector) else { return nil }
        return unsafeBitCast(method_getImplementation(method), to: type)
    }
}

/// CoreGraphics exposes display reconfiguration publicly but keeps the one
/// operation that marks a connected display enabled or disabled private. The
/// symbol is resolved dynamically so an OS that removes it simply disables
/// the button instead of preventing the app from launching.
enum DisplayConfigurationBridge {
    typealias ConfigureEnabledFn = @convention(c) (CGDisplayConfigRef, UInt32, Bool) -> Int32

    private static let coreGraphicsHandle = dlopen(
        "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY)

    static let configureEnabled: ConfigureEnabledFn? = {
        guard let coreGraphicsHandle,
              let pointer = dlsym(coreGraphicsHandle, "CGSConfigureDisplayEnabled") else { return nil }
        return unsafeBitCast(pointer, to: ConfigureEnabledFn.self)
    }()
}
