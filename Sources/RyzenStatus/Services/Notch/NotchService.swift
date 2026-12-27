// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Combine
import IOKit.ps
import SwiftUI

/// Owns presentation only. Clipboard, files, captures, audio and metrics keep
/// their original owners, gates and privacy rules.
final class NotchService: ObservableObject {
    static let shared = NotchService()
    static let fullscreenVisibilityDidChange = Notification.Name("NotchFullscreenVisibilityDidChange")

    @Published var geometry = NotchGeometry(
        screen: CGRect(x: 0, y: 0, width: 1440, height: 900), safeAreaTop: 0, cameraWidth: 0) {
        didSet {
            // A capsule needs the middle's reading, a notch does not: moving
            // between the two starts or stops it, after this change settles.
            guard geometry.floats != oldValue.floats else { return }
            DispatchQueue.main.async { [weak self] in self?.syncCapsuleCenter() }
        }
    }

    @Published var expanded = false
    @Published var showsKeyboardFocus = false
    /// True when macOS refused the island's own shortcut, so Settings can say so.
    @Published var shortcutRegistrationFailed = false
    let hotkey = QuickToolHotkey(id: 81)
    @Published var peeking = false
    @Published var dragPlaceholder = false
    weak var directMediaDropWorkspace: MediaWorkspaceSelection?
    @Published var choosingFileDropDestination = false
    @Published var targetsMediaDrop = false
    @Published var selectedMetric: MetricDetailKind?
    @Published var captureControls: ScreenCaptureSelectionOptions?
    @Published var captureControlsCollapsed = false
    @Published var captureSelectionInProgress = false
    @Published var pinned = false
    @Published var selected: NotchModule = .controls {
        // The companion watching from the menu bar glances at the new page.
        didSet { if selected != oldValue { mascotPerch.glance(); mascotFriendPerch.glance() } }
    }

    @Published var showingAppPanel = false
    @Published var showingSections = false
    @Published var sectionQuery = ""
    @Published var highlightedSection: NotchModule? { didSet { revealHighlightedSection() } }
    /// The gallery's first visible row; the rows above it have stepped away.
    @Published var sectionRow = 0
    @Published var modules: [NotchModule] = []
    @Published var notice: NotchNotice?
    @Published var noticeExpanded = false
    /// A compact notice stays drawn while the island closes around it.
    @Published var departingNotice: NotchNotice?
    @Published var departingMusic: NotchCompactMusicSnapshot?
    /// The compact track on screen when a new song arrives, kept while the
    /// song's notice waits for playback to settle, so the notice rather than
    /// the strip is where the new song first appears.
    @Published var heldMusic: NotchCompactMusicSnapshot?
    @Published var captureActions: AnyView?
    /// The clipboard page keeps its filter here, and the header's magnifier asks
    /// it to open the search, so both can sit in the header and not in the page.
    /// The filter lasts one opening, as it did while the page kept it.
    @Published var clipboardPinnedOnly = false
    @Published var clipboardSearchRequest = 0
    @Published var captureContent: AnyView?
    /// Bumped when Command-W asks the Scratchpad page to close its selected
    /// pad, so the confirmation stays in the page as it does in the floating pad.
    @Published var scratchpadCloseSerial = 0
    /// Find runs against the island's own text view, which the page holds;
    /// the key arrives here, so it is passed on the way Command-W already is.
    @Published var scratchpadFindSerial = 0
    var scratchpadFindAction = NSTextFinder.Action.showFindInterface
    /// The last ⌘1–⌘9 pressed on the Clipboard page, which the page turns
    /// into a paste of the entry at that place.
    @Published var clipboardPastePress: NotchClipboardPastePress?
    /// Whether the island panel holds the keyboard. Opened by hover, or left
    /// open while another app is active, it does not, and its shortcuts then
    /// reach the app in front instead.
    @Published var panelIsKey = false
    @Published var captureContentHeight: CGFloat?
    /// Kept after closing, so the next Fan Control detail opens at its size.
    @Published var power = PowerReading()
    @Published var musicDetailVisible = false
    /// Set by the open island while a level reading shows below its page.
    @Published var levelRowVisible = false

    var windowHost: NotchWindowHost?
    /// The companion in the menu bar while a floating island is open below it.
    let mascotPerch = NotchMascotPerch()
    /// The friend, perched on the bar beside the companion.
    let mascotFriendPerch = NotchMascotPerch()
    let blurBackdrop = NotchBlurBackdrop()
    var captureControlsCancel: (() -> Void)?
    var captureControlsSubscription: AnyCancellable?
    var captureControlsWork: DispatchWorkItem?
    var heldDrag = false
    /// Closes the island once a shelf tile dragged out of it stays out.
    var shelfDragExitWork: DispatchWorkItem?
    var observers: [(NotificationCenter, NSObjectProtocol)] = []
    var subscriptions = Set<AnyCancellable>()
    var eventMonitors: [Any] = []
    var screenEdgeClickMonitors: [Any] = []
    var screenEdgePress: (area: CGRect, point: CGPoint, notice: NotchNotice?)?
    var captureControlsMonitors: [Any] = []
    var hiddenHoverMonitors: [Any] = []
    var hoverExitMonitors: [Any] = []
    var hoverWork: DispatchWorkItem?
    /// Set by a notice that replaces one of its own kind, for the refresh it
    /// triggers, so the island eases to the new width rather than springing.
    var noticeFitsInPlace = false
    var noticeWork: DispatchWorkItem?
    var departureWork: DispatchWorkItem?
    /// A message that arrived while a busier notice, such as the volume,
    /// had the island. It takes its turn when that notice ends.
    var waitingNotification: NotchSystemNotification?
    var musicDepartureWork: DispatchWorkItem?
    var presentedMusic: NotchCompactMusicSnapshot?
    var trackWork: DispatchWorkItem?
    /// A new song with no strip song to keep in its place stays out of the
    /// closed island until its notice, as scheduleTrackNotice() explains.
    var awaitsTrackNotice = false
    var powerSource: CFRunLoopSource?
    var powerSampler: PowerSampler?
    var captureID: UUID?
    var captureFallback: (() -> Void)?
    var captureClose: (() -> Void)?
    var captureDismiss: (() -> Void)?
    var captureHover: ((Bool) -> Void)?
    var captureClosesOnCollapse = false
    var inside = false {
        didSet { windowHost?.setPointerOver(inside) }
    }
    var hoverEmphasized = false
    var activitySelection = NotchActivitySelection()
    var activityPickerMenuOpen = false
    var hoverState = NotchHoverState()
    var openedByHover = false
    /// A click inside the open island, which may be what brings another app forward.
    var clickedSinceOpening = false
    /// A key typed into one of the open island's text fields.
    var typedSinceOpening = false
    /// The closed strip's cover and the music page's artwork, read for the
    /// cover's flight between them.
    weak var stripCoverProbe: NotchCoverProbeView?
    weak var pageCoverProbe: NotchCoverProbeView?
    var coverFlightGeneration = 0
    /// Whether the open detail was reached from inside the island, so Escape
    /// steps back to its page as the Back button does. A detail the island
    /// opened on, from the menu bar for instance, has nothing behind it and
    /// closes like the menu panel.
    var detailHasPage = false
    /// What a page shows over its own content, such as the mixer's options or
    /// the month grid, and how to close it; Escape closes it before the page.
    var pageLayers: [NotchModule: () -> Void] = [:]
    var trackingMenu = false
    var fileInteractionActive = false
    /// A section's title follows the sections button unless the same action
    /// floats beside the island. Read with the floating buttons rather than on
    /// every layout pass, which would decode them each time.
    var headerShowsSectionsButton = false
    /// Up and measuring its display. Settings previews read the island's
    /// size only then.
    var running = false
    var session = NotchSessionState()
    /// Brings the island back when a logout, restart or shutdown is cancelled.
    var powerOffRecovery: DispatchWorkItem?
    @Published var hiddenInFullscreen = false {
        didSet {
            guard hiddenInFullscreen != oldValue else { return }
            NotificationCenter.default.post(name: Self.fullscreenVisibilityDidChange, object: self,
                                            userInfo: ["hidden": hiddenInFullscreen])
        }
    }
    var settingsSignature = ""
    var gesture = NotchGestureSupport()
    var pullCommit = NotchPullCommit()
    var pullWatchdog: DispatchWorkItem?
    var sectionScroll = NotchSectionScroll()
    var volumeBaseline: Double?
    var muteBaseline: Bool?
    var volumeDeviceUID: String?
    /// System uptime until which an output change counts as the island's own.
    var ownVolumeAdjustmentUntil: TimeInterval = 0
    var pendingNativeVolumeKey: NotchNativeVolumeKey?
    /// When the output last moved its own level, so the rest of that ramp
    /// stays quiet with it.
    var lastVolumeRide: TimeInterval = -.infinity
    /// The source the layout notice last read, so a repeated announcement of
    /// the same source, and the one the system posts at launch, say nothing.
    var inputSourceID: String?
    /// The accepted Command Bar selection awaiting its source-change reading.
    var ownInputSourceID: String?
    /// The subscription to switches the app makes on the person's behalf,
    /// held so it can leave the channel when the route changes or the island
    /// stops. It is a token rather than a service reference: the borrow must
    /// work with no island to tell.
    var ownSwitchObserver: UUID?
    var notchNeedsMonitor = false
    var menuSpaceTimer: Timer?
    /// The CG-only check for status items under an idle island, between the
    /// slower AX measurements, while the pointer is on it or it is aside.
    var statusItemOverlapTimer: Timer?
    var hostedStatusTimer: Timer?
    var readingHostedStatusItems = false
    var hostedStatusGeneration = 0
    var lastHostedStatusRead: TimeInterval = -.infinity
    var hostedStatusFrames: [CGDirectDisplayID: [CGRect]] = [:]
    /// The status windows the CG check last found over the resting footprint.
    var cgStatusItems: [CGRect] = []
    var checkedStatusItemFrame: CGRect?
    /// Follow the pointer only while a status item lies under the resting
    /// island and the pointer is on the island or on the item it left to.
    var statusItemPointerMonitors: [Any] = []
    /// A release put the island back under the pointer. Its next move can
    /// start a fresh hover even if AppKit reports no new entry.
    var awaitingStatusItemMove = false
    var appFullscreenTimer: Timer?
    var appFullscreenDisplays: Set<CGDirectDisplayID> = []
    /// Whether a full-screen Space, not an app's own full screen, hides the island.
    var hiddenByFullscreenSpace = false
    /// Set while an app's own full screen ends, so the hidden island returns with motion.
    var revealingFromAppFullscreen = false
    var menuSpaceReading = false
    var menuSpaceGeneration = 0
    /// The last room a measurement, or the cover-menus fallback, asked for,
    /// before a status item under the pointer temporarily hides the island.
    var menuSpaceRoom: CGFloat?
    /// The resting island has stepped aside for a status item the pointer is
    /// on. An item lying under it with the pointer elsewhere changes nothing:
    /// a menu bar that stays full would keep the island away for good.
    var statusItemOverlap = false
    /// The footprint the island left when it stepped aside. The island
    /// shrinks once hidden, so clearing against its new size would flip back
    /// and forth while the pointer stays on the item.
    var statusItemOverlapHold: CGRect?
    /// The display the held footprint was taken on. With separate Spaces the
    /// island can follow the pointer elsewhere while the item stays behind;
    /// the rectangle then no longer describes this island.
    var statusItemOverlapScreen: CGRect?
    var menuBarMeasurements = NotchMenuBarMeasurements()
    var screenRefreshWork: DispatchWorkItem?
    var preferenceSyncWork: DispatchWorkItem?
    let menuSpaceQueue = DispatchQueue(label: "com.ryzenstatus.notch-menu-space", qos: .utility)
    /// Set while the live window is on its way to another display, so the copy
    /// there stays up until that window has been drawn for it and ordered in.
    var mirrorHeldForArrival: CGDirectDisplayID?
    /// Bumped on every move, so a reveal queued for the display just left does
    /// not order the window in after a newer move, or after the island stops.
    var relocationTicket = 0
    /// The display the island is on. The pointer choice keeps it there until
    /// the island rests, so a preference sync never moves an open island.
    var displayID: CGDirectDisplayID?
    var followsPointer = false
    /// Every other display shows a copy of the closed island.
    var showsOnAllDisplays = false
    /// A capsule names a song only for a moment as it starts.
    @Published var capsuleMusicTitleShown = false
    /// The part of the closed music strip under the pointer, as the strip reports it.
    @Published var musicStripPointer: NotchMusicStripPart?
    /// The calendar Join icon under the pointer on a floating capsule, where
    /// the activation button covers the whole strip and must join instead of
    /// opening Calendar.
    @Published var calendarJoinHovered = false
    /// The pointer rested on the strip's cover, so the strip names the song
    /// until the pointer leaves the island.
    @Published var musicStripNamed = false
    /// What a click on the strip's button asked for, shown at once while a
    /// player the island writes to directly answers. It gives way to the
    /// player's word, or after a moment to a player that never answers.
    @Published var musicStripRequest: Bool?
    /// A song paused from the strip's button stays on the island while the
    /// pointer does, so the same button can play it again. Held by its player
    /// and recording, so no other song paused meanwhile takes its place.
    var musicStripHeldSong: NowPlayingPlaybackContext?
    /// The held song as its strip last showed it, which a player can drop for
    /// a moment and give back as a new recording.
    var musicStripHeldMusic: NotchCompactMusicSnapshot?
    var musicNamingWork: DispatchWorkItem?
    var musicRequestWork: DispatchWorkItem?
    /// The next refresh fits the strip to its name, or back, without a swing.
    var musicStripFitsInPlace = false
    /// The companion's stroll through the closed island, or its moment out
    /// over what the island shows.
    @Published var mascotVisit: NotchMascotVisit? {
        didSet { noteMascotStirred() }
    }
    /// What the island shows steps aside while the companion is out over it,
    /// and comes back as a cameo heads home behind the camera.
    @Published var mascotStepsAside = false
    var mascotStepBackWork: DispatchWorkItem?
    var mascotVisitWork: DispatchWorkItem?
    var nextMascotVisitWork: DispatchWorkItem?
    /// Visits were on at the last preference sync, so turning them on is greeted.
    var mascotVisitsWereOn = false
    /// How often it visited as of the last preference sync.
    var mascotFrequencyAtSync: NotchMascotVisitFrequency?
    /// Whether the companion was on at the last preference sync, nil before the first.
    var mascotWasEnabled: Bool?
    /// The side it rested on at the last preference sync, nil before the first.
    var mascotSideAtSync: NotchMascotSide?
    /// Whether it hid in the island when idle at the last preference sync,
    /// nil before the first.
    var mascotHidesAtSync: Bool?
    /// Hidden in the island: the closed island keeps its own size without
    /// it, and it comes out only to visit or to react.
    @Published var mascotTucked = false
    /// When it last did something, or came to rest, on the media clock.
    var mascotStirred: CFTimeInterval = -.infinity
    var mascotTuckWork: DispatchWorkItem?
    /// A hide that came due during a play between the two waits for it to end.
    var mascotTuckDeferred = false
    var lastMascotIslandPat: CFTimeInterval = -.infinity
    /// The last reaction published for the companion to play where it rests.
    @Published var mascotReaction: NotchMascotReactionEvent? {
        didSet {
            noteMascotStirred()
            echoMascotFriend(mascotReaction)
        }
    }
    /// The friend resting in the island answers each reaction a moment
    /// later with a take of its own.
    @Published var mascotFriendReaction: NotchMascotReactionEvent?
    var mascotFriendEchoWork: DispatchWorkItem?
    /// What flies between the two resting in the island during a play, and
    /// the little bursts over them.
    @Published var mascotIslandFlight: NotchMascotIslandFlightEvent?
    @Published var mascotIslandBurst: NotchMascotIslandBurstEvent?
    @Published var mascotIslandMarker: NotchMascotIslandMarkerEvent?
    /// The Pocket Card is open over the island.
    @Published var mascotPocketCardShown = false
    /// A play asked for from the Pocket Card while the island was open: it
    /// plays once the island rests closed again.
    var pendingMascotPlay: NotchMascotIslandPlay?
    var lastMascotRPGTick: CFTimeInterval = CACurrentMediaTime()
    /// A play the two in the island are in the middle of: the friend leaves
    /// the companion's moves to it rather than echoing them.
    var mascotIslandPlaying = false
    /// The play under way is one of them alone with what it wears.
    var mascotIslandSolo = false
    var lastMascotItemUse: CFTimeInterval = CACurrentMediaTime()
    var nextSummonedEncounter = 0
    /// What the Mac or the calendar brought while the companion could not show it.
    var pendingMascotOccasion: (occasion: NotchMascotOccasion, until: CFTimeInterval)?
    var nextPreviewedOccasion = 0
    lazy var mascotFireworks = NotchMascotPlayStage()
    /// The booms still to come, and putting the fireworks away.
    var mascotFireworksWork: [DispatchWorkItem] = []
    var mascotIslandPlayWork: [DispatchWorkItem] = []
    var mascotIslandPlayTick: DispatchWorkItem?
    var mascotIslandPlaysRecent: [NotchMascotIslandPlay.Kind] = []
    var lastMascotIslandPlay: CFTimeInterval = CACurrentMediaTime()
    /// A reaction waiting for the companion to show, until its deadline, and
    /// not before its time when it was asked to wait.
    var pendingMascotReaction: (reaction: NotchMascotReaction, deadline: CFTimeInterval,
                                        notBefore: CFTimeInterval)?
    var mascotReactionFlushWork: DispatchWorkItem?
    var mascotReactionGate = NotchMascotReactionGate()
    /// When music last brought it out, on the media clock.
    var lastMascotGroove: CFTimeInterval = -.infinity
    /// Whether Keep Awake held the Mac up when the companion last looked,
    /// nil before it first did.
    var mascotSawKeepAwake: Bool?
    /// Whether an AI agent was at work when the companion last looked, nil
    /// before it first did, and when it last handed the island to one.
    var mascotSawAgents: Bool?
    /// The calendar countdown the island showed when the companion last looked.
    var mascotSawCountdown: NotchCalendarCountdown?
    var lastMascotAgentStart: CFTimeInterval = -.infinity
    /// The companion is out in the Command Bar's drop, and the island rests without it.
    @Published var mascotInBar = false
    /// The companion is out on the desktop, and the island rests without it.
    @Published var mascotOnDesktop = false
    /// The companion out on the desktop, in a window of its own.
    lazy var mascotDesktop: NotchMascotDesktop = {
        let desktop = NotchMascotDesktop()
        desktop.restingPlace = { [weak self] in self?.mascotDesktopEntrance() }
        desktop.cameHome = { [weak self] mood in self?.mascotCameHome(mood) }
        desktop.openSettings = { [weak self] in self?.openCompanionSettings() }
        desktop.openShop = { [weak self] in self?.openCompanionSettings(shop: true) }
        return desktop
    }()
    /// The friend picked to live with it: it rests in the closed island on
    /// the camera's other side and comes out onto the desktop the same way.
    lazy var mascotFriend: NotchMascotDesktop = {
        let friend = NotchMascotDesktop(leads: false)
        friend.restingPlace = { [weak self] in self?.mascotFriendEntrance() }
        friend.cameHome = { [weak self] _ in self?.mascotFriendCameHome() }
        friend.openSettings = { [weak self] in self?.openCompanionSettings() }
        friend.openShop = { [weak self] in self?.openCompanionSettings(shop: true) }
        return friend
    }()
    /// Everyone out on the desktop: the two of the island and the guests
    /// that come by, what they play in pairs and all together, and between.
    lazy var mascotGang: NotchMascotGang = {
        let gang = NotchMascotGang(lead: mascotDesktop, friend: mascotFriend)
        gang.allowed = {
            NotchMascotSupport.friendsPlay() && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                && !ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        gang.music = { NowPlayingService.shared.playback?.isPlaying == true }
        gang.level = { NotchMascotSupport.shownLevel() }
        gang.canHost = { [weak self] in
            guard let self else { return false }
            return self.running && !self.suspended && self.panel != nil
        }
        gang.openSettings = { [weak self] in self?.openCompanionSettings() }
        gang.openShop = { [weak self] in self?.openCompanionSettings(shop: true) }
        return gang
    }()
    /// The friend is out on the desktop, and its wing rests without it.
    @Published var mascotFriendOut = false
    var mascotFriendWork: DispatchWorkItem?
    /// It came out after the companion on a walk of the companion's own,
    /// and goes back in with it.
    var mascotFriendTagsAlong = false
    /// The friend picked when the companion was last kept in step, so one
    /// picked while the companion is out comes out to join it once.
    var mascotFriendPicked = NotchMascotSupport.desktopFriend()?.style
    /// Which of the two a drag begun in the closed island pulls out.
    enum MascotGrabTarget { case companion, friend }
    var mascotGrabTarget: MascotGrabTarget?
    /// The companion stands in the window's own layer while the island opens
    /// or closes around it, and the strip and the page leave theirs out.
    @Published var mascotBridging = false
    var mascotBridgeWork: DispatchWorkItem?
    /// Where the stand-in is headed: the island at rest, the open island or a notice.
    enum MascotBridgeTarget: Equatable { case rest, resident, notice(NotchNotice) }
    var mascotBridgeTarget: MascotBridgeTarget?
    /// How high the stand-in hops for a reaction, as the strip it stands for does.
    var mascotBridgeLift: CGFloat = 0
    /// The closed island showed the companion at rest as of the last refresh.
    /// Activities arrive on live state before the next one runs, so the
    /// island can still tell the companion was there and crossfade from it.
    var mascotRestedInView = false {
        didSet {
            if oldValue, !mascotRestedInView { mascotLeftRest = CACurrentMediaTime() }
            if !oldValue, mascotRestedInView {
                mascotBackAtRest = CACurrentMediaTime()
                noteMascotStirred()
                mascotReturnedToRest()
                // A reaction asked for as it came back waits for it to show.
                if pendingMascotReaction != nil { flushMascotReaction() }
            }
        }
    }
    var mascotLeftRest: CFTimeInterval = -.infinity
    /// When the island last drew it back at rest, crossfading in.
    var mascotBackAtRest: CFTimeInterval = -.infinity
    /// The Command Bar open inside the island, in place of its pages.
    @Published var showingCommandBar = false
    @Published var commandBarHeight: CGFloat?
    /// The bar's height as SwiftUI measured it, until the next turn of the main loop.
    var measuredCommandBarHeight: CGFloat?
    var musicTitleWork: DispatchWorkItem?
    /// What the capsule's middle shows beside a closed song, by the centre
    /// preference; nil leaves only the cover and the bars.
    @Published var capsuleCenterText: String?
    var capsuleCenterTimer: Timer?
    var mirrors: [CGDirectDisplayID: NotchMirror] = [:]
    /// Displays in full screen, a Space or an app's own, read as it changes.
    var fullscreenDisplays: Set<CGDirectDisplayID> = []
    /// The part of `fullscreenDisplays` that shows a full-screen Space.
    var fullscreenSpaceDisplays: Set<CGDirectDisplayID> = []
    /// Copies an app's own full screen hid with motion, so they return with it.
    var mirrorsHiddenByApp: Set<CGDirectDisplayID> = []
    var pointerMonitors: [Any] = []
    var pointerFollowWork: DispatchWorkItem?
    /// How long the pointer stays on another display before the island
    /// follows, so passing over a display edge does not move it.
    static let pointerFollowDelay: TimeInterval = 0.2

    private init() {
        hotkey.onPress = { [weak self] in self?.toggleFromShortcut() }
    }

    /// The last banner's capsule. A banner replacing it keeps at least its
    /// width, so a burst of messages does not resize the island with each one.
    var bannerCapsuleWidth: CGFloat = 0

    /// Only a laptop reports its lid, and only a laptop can lose its
    /// built-in screen while it keeps running.
    static let hasLid = BrightnessService.lidClosed() != nil
}

extension NSScreen {
    var notchDisplayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}
