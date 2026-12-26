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

    @Published private(set) var geometry = NotchGeometry(
        screen: CGRect(x: 0, y: 0, width: 1440, height: 900), safeAreaTop: 0, cameraWidth: 0) {
        didSet {
            // A capsule needs the middle's reading, a notch does not: moving
            // between the two starts or stops it, after this change settles.
            guard geometry.floats != oldValue.floats else { return }
            DispatchQueue.main.async { [weak self] in self?.syncCapsuleCenter() }
        }
    }
    @Published private(set) var expanded = false
    @Published private(set) var showsKeyboardFocus = false
    /// True when macOS refused the island's own shortcut, so Settings can say so.
    @Published private(set) var shortcutRegistrationFailed = false
    private let hotkey = QuickToolHotkey(id: 81)
    @Published private(set) var peeking = false
    @Published private(set) var dragPlaceholder = false
    weak var directMediaDropWorkspace: MediaWorkspaceSelection?
    @Published private(set) var choosingFileDropDestination = false
    @Published private(set) var targetsMediaDrop = false
    @Published private(set) var selectedMetric: MetricDetailKind?
    @Published private(set) var captureControls: ScreenCaptureSelectionOptions?
    @Published private(set) var captureControlsCollapsed = false
    @Published private(set) var captureSelectionInProgress = false
    @Published var pinned = false
    @Published private(set) var selected: NotchModule = .controls {
        // The companion watching from the menu bar glances at the new page.
        didSet { if selected != oldValue { mascotPerch.glance(); mascotFriendPerch.glance() } }
    }
    @Published private(set) var showingAppPanel = false
    @Published private(set) var showingSections = false
    @Published private(set) var sectionQuery = ""
    @Published var highlightedSection: NotchModule? { didSet { revealHighlightedSection() } }
    /// The gallery's first visible row; the rows above it have stepped away.
    @Published private(set) var sectionRow = 0
    @Published private(set) var modules: [NotchModule] = []
    @Published private(set) var notice: NotchNotice?
    @Published private(set) var noticeExpanded = false
    /// A compact notice stays drawn while the island closes around it.
    @Published private(set) var departingNotice: NotchNotice?
    @Published private(set) var departingMusic: NotchCompactMusicSnapshot?
    /// The compact track on screen when a new song arrives, kept while the
    /// song's notice waits for playback to settle, so the notice rather than
    /// the strip is where the new song first appears.
    @Published private(set) var heldMusic: NotchCompactMusicSnapshot?
    @Published private(set) var captureActions: AnyView?
    /// The clipboard page keeps its filter here, and the header's magnifier asks
    /// it to open the search, so both can sit in the header and not in the page.
    /// The filter lasts one opening, as it did while the page kept it.
    @Published var clipboardPinnedOnly = false
    @Published private(set) var clipboardSearchRequest = 0
    func requestClipboardSearch() { clipboardSearchRequest += 1 }
    @Published private(set) var captureContent: AnyView?
    /// Bumped when Command-W asks the Scratchpad page to close its selected
    /// pad, so the confirmation stays in the page as it does in the floating pad.
    @Published private(set) var scratchpadCloseSerial = 0
    /// Find runs against the island's own text view, which the page holds;
    /// the key arrives here, so it is passed on the way Command-W already is.
    @Published private(set) var scratchpadFindSerial = 0
    private(set) var scratchpadFindAction = NSTextFinder.Action.showFindInterface
    /// The last ⌘1–⌘9 pressed on the Clipboard page, which the page turns
    /// into a paste of the entry at that place.
    @Published private(set) var clipboardPastePress: NotchClipboardPastePress?
    /// Whether the island panel holds the keyboard. Opened by hover, or left
    /// open while another app is active, it does not, and its shortcuts then
    /// reach the app in front instead.
    @Published private(set) var panelIsKey = false
    @Published private var captureContentHeight: CGFloat?
    /// Kept after closing, so the next Fan Control detail opens at its size.
    @Published private(set) var power = PowerReading()
    @Published private var musicDetailVisible = false
    /// Set by the open island while a level reading shows below its page.
    @Published private var levelRowVisible = false

    private var windowHost: NotchWindowHost?
    /// The companion in the menu bar while a floating island is open below it.
    private let mascotPerch = NotchMascotPerch()
    /// The friend, perched on the bar beside the companion.
    private let mascotFriendPerch = NotchMascotPerch()
    private let blurBackdrop = NotchBlurBackdrop()
    private var panel: NotchPanel? { windowHost?.panel }
    private var captureControlsCancel: (() -> Void)?
    private var captureControlsSubscription: AnyCancellable?
    private var captureControlsWork: DispatchWorkItem?
    private var heldDrag = false
    /// Closes the island once a shelf tile dragged out of it stays out.
    private var shelfDragExitWork: DispatchWorkItem?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var subscriptions = Set<AnyCancellable>()
    private var eventMonitors: [Any] = []
    private var screenEdgeClickMonitors: [Any] = []
    private var screenEdgePress: (area: CGRect, point: CGPoint, notice: NotchNotice?)?
    private var captureControlsMonitors: [Any] = []
    private var hiddenHoverMonitors: [Any] = []
    private var hoverExitMonitors: [Any] = []
    private var hoverWork: DispatchWorkItem?
    /// Set by a notice that replaces one of its own kind, for the refresh it
    /// triggers, so the island eases to the new width rather than springing.
    private var noticeFitsInPlace = false
    private var noticeWork: DispatchWorkItem?
    private var departureWork: DispatchWorkItem?
    /// A message that arrived while a busier notice, such as the volume,
    /// had the island. It takes its turn when that notice ends.
    private var waitingNotification: NotchSystemNotification?
    private var musicDepartureWork: DispatchWorkItem?
    private var presentedMusic: NotchCompactMusicSnapshot?
    private var trackWork: DispatchWorkItem?
    /// A new song with no strip song to keep in its place stays out of the
    /// closed island until its notice, as scheduleTrackNotice() explains.
    private var awaitsTrackNotice = false
    private var powerSource: CFRunLoopSource?
    private var powerSampler: PowerSampler?
    private var captureID: UUID?
    private var captureFallback: (() -> Void)?
    private var captureClose: (() -> Void)?
    private var captureDismiss: (() -> Void)?
    private var captureHover: ((Bool) -> Void)?
    private var captureClosesOnCollapse = false
    private var inside = false {
        didSet { windowHost?.setPointerOver(inside) }
    }
    private var hoverEmphasized = false
    private var activitySelection = NotchActivitySelection()
    private var activityPickerMenuOpen = false
    private var hoverState = NotchHoverState()
    private var openedByHover = false
    /// A click inside the open island, which may be what brings another app forward.
    private var clickedSinceOpening = false
    /// A key typed into one of the open island's text fields.
    private var typedSinceOpening = false
    /// An editable field in the island holds the keyboard.
    private var editingText: Bool {
        (panel?.firstResponder as? NSTextView)?.isEditable == true
    }
    private var typingHoldsIsland: Bool {
        NotchSupport.holdsForTyping(panelIsKey: panel?.isKeyWindow == true,
                                    typedSinceOpening: typedSinceOpening, editingText: editingText)
    }
    /// The closed strip's cover and the music page's artwork, read for the
    /// cover's flight between them.
    private weak var stripCoverProbe: NotchCoverProbeView?
    private weak var pageCoverProbe: NotchCoverProbeView?
    private var coverFlightGeneration = 0
    /// Whether the open detail was reached from inside the island, so Escape
    /// steps back to its page as the Back button does. A detail the island
    /// opened on, from the menu bar for instance, has nothing behind it and
    /// closes like the menu panel.
    private var detailHasPage = false
    /// What a page shows over its own content, such as the mixer's options or
    /// the month grid, and how to close it; Escape closes it before the page.
    private var pageLayers: [NotchModule: () -> Void] = [:]
    private var trackingMenu = false
    private var fileInteractionActive = false
    /// A section's title follows the sections button unless the same action
    /// floats beside the island. Read with the floating buttons rather than on
    /// every layout pass, which would decode them each time.
    private var headerShowsSectionsButton = false
    /// A screenshot preview stays when the pointer leaves or another app
    /// activates. It leaves on its own timer or on a click elsewhere.
    private var keepsWorkingSurface: Bool { keepsSurfaceOnClick || showsCapturePreview }
    private var keepsSurfaceOnClick: Bool {
        pinned || trackingMenu || NSApp.modalWindow != nil || panel?.attachedSheet != nil
            || NotchLyricsImporter.shared.isImporting
            // Like the lyrics chooser, these panels stand beside the island
            // instead of hanging from it; a click in them is not a click away.
            || (expanded && MediaWorkspaceView.panelModalActive)
            || (expanded && selected == .downloads && NotchDownloadService.shared.isChoosingFolder)
            || (expanded && selected == .scratchpad && ScratchpadService.shared.modalInteractionActive)
            || (expanded && showingAppPanel && WallpaperService.shared.isChoosingSource)
            || (expanded && !showingSections && selected == .calendar && Permissions.shared.keepsCalendarPrompt)
            || (expanded && !showingSections && selected == .files && fileInteractionActive)
            // AirDrop's window is drawn by macOS, so a click in it, such as
            // choosing the device, would read as a click away.
            || (expanded && !showingSections && selected == .files && ShelfSharePresenter.isSending)
            || CameraPreviewService.shared.keepsNotchPermissionPrompt
            || (expanded && !showingSections && selected == .tools && (QuickLauncherService.shared.activeUtility != nil || QuickLauncherService.shared.isEditing))
    }
    private var showsCapturePreview: Bool {
        expanded && !showingSections && selected == .captures && captureContent != nil
    }
    /// Up and measuring its display. Settings previews read the island's
    /// size only then.
    private(set) var running = false
    private var session = NotchSessionState()
    /// Brings the island back when a logout, restart or shutdown is cancelled.
    private var powerOffRecovery: DispatchWorkItem?
    private var suspended: Bool { !session.canPresent }
    @Published private(set) var hiddenInFullscreen = false {
        didSet {
            guard hiddenInFullscreen != oldValue else { return }
            NotificationCenter.default.post(name: Self.fullscreenVisibilityDidChange, object: self,
                                            userInfo: ["hidden": hiddenInFullscreen])
        }
    }
    private var settingsSignature = ""
    private var gesture = NotchGestureSupport()
    private var pullCommit = NotchPullCommit()
    private var pullWatchdog: DispatchWorkItem?
    private var sectionScroll = NotchSectionScroll()
    private var volumeBaseline: Double?
    private var muteBaseline: Bool?
    private var volumeDeviceUID: String?
    /// System uptime until which an output change counts as the island's own.
    private var ownVolumeAdjustmentUntil: TimeInterval = 0
    private var pendingNativeVolumeKey: NotchNativeVolumeKey?
    /// When the output last moved its own level, so the rest of that ramp
    /// stays quiet with it.
    private var lastVolumeRide: TimeInterval = -.infinity
    /// The source the layout notice last read, so a repeated announcement of
    /// the same source, and the one the system posts at launch, say nothing.
    private var inputSourceID: String?
    /// The accepted Command Bar selection awaiting its source-change reading.
    private var ownInputSourceID: String?
    /// The subscription to switches the app makes on the person's behalf,
    /// held so it can leave the channel when the route changes or the island
    /// stops. It is a token rather than a service reference: the borrow must
    /// work with no island to tell.
    private var ownSwitchObserver: UUID?
    private var notchNeedsMonitor = false
    private var menuSpaceTimer: Timer?
    /// The CG-only check for status items under an idle island, between the
    /// slower AX measurements, while the pointer is on it or it is aside.
    private var statusItemOverlapTimer: Timer?
    private var hostedStatusTimer: Timer?
    private var readingHostedStatusItems = false
    private var hostedStatusGeneration = 0
    private var lastHostedStatusRead: TimeInterval = -.infinity
    private var hostedStatusFrames: [CGDirectDisplayID: [CGRect]] = [:]
    /// The status windows the CG check last found over the resting footprint.
    private var cgStatusItems: [CGRect] = []
    private var checkedStatusItemFrame: CGRect?
    /// Follow the pointer only while a status item lies under the resting
    /// island and the pointer is on the island or on the item it left to.
    private var statusItemPointerMonitors: [Any] = []
    /// A release put the island back under the pointer. Its next move can
    /// start a fresh hover even if AppKit reports no new entry.
    private var awaitingStatusItemMove = false
    private var appFullscreenTimer: Timer?
    private var appFullscreenDisplays: Set<CGDirectDisplayID> = []
    /// Whether a full-screen Space, not an app's own full screen, hides the island.
    private var hiddenByFullscreenSpace = false
    /// Set while an app's own full screen ends, so the hidden island returns with motion.
    private var revealingFromAppFullscreen = false
    private var menuSpaceReading = false
    private var menuSpaceGeneration = 0
    /// The last room a measurement, or the cover-menus fallback, asked for,
    /// before a status item under the pointer temporarily hides the island.
    private var menuSpaceRoom: CGFloat?
    /// The resting island has stepped aside for a status item the pointer is
    /// on. An item lying under it with the pointer elsewhere changes nothing:
    /// a menu bar that stays full would keep the island away for good.
    private var statusItemOverlap = false
    /// The footprint the island left when it stepped aside. The island
    /// shrinks once hidden, so clearing against its new size would flip back
    /// and forth while the pointer stays on the item.
    private var statusItemOverlapHold: CGRect?
    /// The display the held footprint was taken on. With separate Spaces the
    /// island can follow the pointer elsewhere while the item stays behind;
    /// the rectangle then no longer describes this island.
    private var statusItemOverlapScreen: CGRect?
    private var menuBarMeasurements = NotchMenuBarMeasurements()
    private var screenRefreshWork: DispatchWorkItem?
    private var preferenceSyncWork: DispatchWorkItem?
    private let menuSpaceQueue = DispatchQueue(label: "com.ryzenstatus.notch-menu-space", qos: .utility)
    /// Set while the live window is on its way to another display, so the copy
    /// there stays up until that window has been drawn for it and ordered in.
    private var mirrorHeldForArrival: CGDirectDisplayID?
    /// Bumped on every move, so a reveal queued for the display just left does
    /// not order the window in after a newer move, or after the island stops.
    private var relocationTicket = 0
    /// The display the island is on. The pointer choice keeps it there until
    /// the island rests, so a preference sync never moves an open island.
    private var displayID: CGDirectDisplayID?
    private var followsPointer = false
    /// Every other display shows a copy of the closed island.
    private var showsOnAllDisplays = false
    /// A capsule names a song only for a moment as it starts.
    @Published private(set) var capsuleMusicTitleShown = false
    /// The part of the closed music strip under the pointer, as the strip reports it.
    @Published private(set) var musicStripPointer: NotchMusicStripPart?
    /// The calendar Join icon under the pointer on a floating capsule, where
    /// the activation button covers the whole strip and must join instead of
    /// opening Calendar.
    @Published private(set) var calendarJoinHovered = false
    /// The pointer rested on the strip's cover, so the strip names the song
    /// until the pointer leaves the island.
    @Published private(set) var musicStripNamed = false
    /// What a click on the strip's button asked for, shown at once while a
    /// player the island writes to directly answers. It gives way to the
    /// player's word, or after a moment to a player that never answers.
    @Published private(set) var musicStripRequest: Bool?
    /// A song paused from the strip's button stays on the island while the
    /// pointer does, so the same button can play it again. Held by its player
    /// and recording, so no other song paused meanwhile takes its place.
    private var musicStripHeldSong: NowPlayingPlaybackContext?
    /// The held song as its strip last showed it, which a player can drop for
    /// a moment and give back as a new recording.
    private var musicStripHeldMusic: NotchCompactMusicSnapshot?
    private var musicNamingWork: DispatchWorkItem?
    private var musicRequestWork: DispatchWorkItem?
    /// The next refresh fits the strip to its name, or back, without a swing.
    private var musicStripFitsInPlace = false
    /// The companion's stroll through the closed island, or its moment out
    /// over what the island shows.
    @Published private(set) var mascotVisit: NotchMascotVisit? {
        didSet { noteMascotStirred() }
    }
    /// What the island shows steps aside while the companion is out over it,
    /// and comes back as a cameo heads home behind the camera.
    @Published private(set) var mascotStepsAside = false
    private var mascotStepBackWork: DispatchWorkItem?
    private var mascotVisitWork: DispatchWorkItem?
    private var nextMascotVisitWork: DispatchWorkItem?
    /// Visits were on at the last preference sync, so turning them on is greeted.
    private var mascotVisitsWereOn = false
    /// How often it visited as of the last preference sync.
    private var mascotFrequencyAtSync: NotchMascotVisitFrequency?
    /// Whether the companion was on at the last preference sync, nil before the first.
    private var mascotWasEnabled: Bool?
    /// The side it rested on at the last preference sync, nil before the first.
    private var mascotSideAtSync: NotchMascotSide?
    /// Whether it hid in the island when idle at the last preference sync,
    /// nil before the first.
    private var mascotHidesAtSync: Bool?
    /// Hidden in the island: the closed island keeps its own size without
    /// it, and it comes out only to visit or to react.
    @Published private(set) var mascotTucked = false
    /// When it last did something, or came to rest, on the media clock.
    private var mascotStirred: CFTimeInterval = -.infinity
    private var mascotTuckWork: DispatchWorkItem?
    /// A hide that came due during a play between the two waits for it to end.
    private var mascotTuckDeferred = false
    private var lastMascotIslandPat: CFTimeInterval = -.infinity
    /// The last reaction published for the companion to play where it rests.
    @Published private(set) var mascotReaction: NotchMascotReactionEvent? {
        didSet {
            noteMascotStirred()
            echoMascotFriend(mascotReaction)
        }
    }
    /// The friend resting in the island answers each reaction a moment
    /// later with a take of its own.
    @Published private(set) var mascotFriendReaction: NotchMascotReactionEvent?
    private var mascotFriendEchoWork: DispatchWorkItem?
    /// What flies between the two resting in the island during a play, and
    /// the little bursts over them.
    @Published private(set) var mascotIslandFlight: NotchMascotIslandFlightEvent?
    @Published private(set) var mascotIslandBurst: NotchMascotIslandBurstEvent?
    @Published private(set) var mascotIslandMarker: NotchMascotIslandMarkerEvent?
    /// The Pocket Card is open over the island.
    @Published var mascotPocketCardShown = false
    /// A play asked for from the Pocket Card while the island was open: it
    /// plays once the island rests closed again.
    private var pendingMascotPlay: NotchMascotIslandPlay?
    private var lastMascotRPGTick: CFTimeInterval = CACurrentMediaTime()
    /// A play the two in the island are in the middle of: the friend leaves
    /// the companion's moves to it rather than echoing them.
    private var mascotIslandPlaying = false
    /// The play under way is one of them alone with what it wears.
    private var mascotIslandSolo = false
    private var lastMascotItemUse: CFTimeInterval = CACurrentMediaTime()
    private var nextSummonedEncounter = 0
    /// What the Mac or the calendar brought while the companion could not show it.
    private var pendingMascotOccasion: (occasion: NotchMascotOccasion, until: CFTimeInterval)?
    private var nextPreviewedOccasion = 0
    private lazy var mascotFireworks = NotchMascotPlayStage()
    /// The booms still to come, and putting the fireworks away.
    private var mascotFireworksWork: [DispatchWorkItem] = []
    private var mascotIslandPlayWork: [DispatchWorkItem] = []
    private var mascotIslandPlayTick: DispatchWorkItem?
    private var mascotIslandPlaysRecent: [NotchMascotIslandPlay.Kind] = []
    private var lastMascotIslandPlay: CFTimeInterval = CACurrentMediaTime()
    /// A reaction waiting for the companion to show, until its deadline, and
    /// not before its time when it was asked to wait.
    private var pendingMascotReaction: (reaction: NotchMascotReaction, deadline: CFTimeInterval,
                                        notBefore: CFTimeInterval)?
    private var mascotReactionFlushWork: DispatchWorkItem?
    private var mascotReactionGate = NotchMascotReactionGate()
    /// When music last brought it out, on the media clock.
    private var lastMascotGroove: CFTimeInterval = -.infinity
    /// Whether Keep Awake held the Mac up when the companion last looked,
    /// nil before it first did.
    private var mascotSawKeepAwake: Bool?
    /// Whether an AI agent was at work when the companion last looked, nil
    /// before it first did, and when it last handed the island to one.
    private var mascotSawAgents: Bool?
    /// The calendar countdown the island showed when the companion last looked.
    private var mascotSawCountdown: NotchCalendarCountdown?
    private var lastMascotAgentStart: CFTimeInterval = -.infinity
    /// The companion is out in the Command Bar's drop, and the island rests without it.
    @Published private(set) var mascotInBar = false
    /// The companion is out on the desktop, and the island rests without it.
    @Published private(set) var mascotOnDesktop = false
    /// The companion out on the desktop, in a window of its own.
    private lazy var mascotDesktop: NotchMascotDesktop = {
        let desktop = NotchMascotDesktop()
        desktop.restingPlace = { [weak self] in self?.mascotDesktopEntrance() }
        desktop.cameHome = { [weak self] mood in self?.mascotCameHome(mood) }
        desktop.openSettings = { [weak self] in self?.openCompanionSettings() }
        desktop.openShop = { [weak self] in self?.openCompanionSettings(shop: true) }
        return desktop
    }()
    /// The friend picked to live with it: it rests in the closed island on
    /// the camera's other side and comes out onto the desktop the same way.
    private lazy var mascotFriend: NotchMascotDesktop = {
        let friend = NotchMascotDesktop(leads: false)
        friend.restingPlace = { [weak self] in self?.mascotFriendEntrance() }
        friend.cameHome = { [weak self] _ in self?.mascotFriendCameHome() }
        friend.openSettings = { [weak self] in self?.openCompanionSettings() }
        friend.openShop = { [weak self] in self?.openCompanionSettings(shop: true) }
        return friend
    }()
    /// Everyone out on the desktop: the two of the island and the guests
    /// that come by, what they play in pairs and all together, and between.
    private lazy var mascotGang: NotchMascotGang = {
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
    @Published private(set) var mascotFriendOut = false
    private var mascotFriendWork: DispatchWorkItem?
    /// It came out after the companion on a walk of the companion's own,
    /// and goes back in with it.
    private var mascotFriendTagsAlong = false
    /// The friend picked when the companion was last kept in step, so one
    /// picked while the companion is out comes out to join it once.
    private var mascotFriendPicked = NotchMascotSupport.desktopFriend()?.style
    /// Which of the two a drag begun in the closed island pulls out.
    private enum MascotGrabTarget { case companion, friend }
    private var mascotGrabTarget: MascotGrabTarget?
    /// The companion stands in the window's own layer while the island opens
    /// or closes around it, and the strip and the page leave theirs out.
    @Published private(set) var mascotBridging = false
    private var mascotBridgeWork: DispatchWorkItem?
    /// Where the stand-in is headed: the island at rest, the open island or a notice.
    private enum MascotBridgeTarget: Equatable { case rest, resident, notice(NotchNotice) }
    private var mascotBridgeTarget: MascotBridgeTarget?
    /// How high the stand-in hops for a reaction, as the strip it stands for does.
    private var mascotBridgeLift: CGFloat = 0
    /// The closed island showed the companion at rest as of the last refresh.
    /// Activities arrive on live state before the next one runs, so the
    /// island can still tell the companion was there and crossfade from it.
    private(set) var mascotRestedInView = false {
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
    private var mascotLeftRest: CFTimeInterval = -.infinity
    /// When the island last drew it back at rest, crossfading in.
    private var mascotBackAtRest: CFTimeInterval = -.infinity
    /// At rest in view as of the last refresh, or until a moment ago, since
    /// another refresh can run between an activity arriving and the island
    /// drawing it: what arrives crossfades from the companion, and a reaction
    /// asked for with it plays where the companion stood.
    var mascotJustRested: Bool { mascotRestedInView || CACurrentMediaTime() - mascotLeftRest < 0.35 }

    /// It stays where it rested to react as an activity takes its place.
    var mascotLingers: Bool {
        if case .linger = mascotVisit?.kind { return true }
        return false
    }
    /// The Command Bar open inside the island, in place of its pages.
    @Published private(set) var showingCommandBar = false
    @Published private var commandBarHeight: CGFloat?
    /// The bar's height as SwiftUI measured it, until the next turn of the main loop.
    private var measuredCommandBarHeight: CGFloat?
    private var musicTitleWork: DispatchWorkItem?
    /// What the capsule's middle shows beside a closed song, by the centre
    /// preference; nil leaves only the cover and the bars.
    @Published private(set) var capsuleCenterText: String?
    private var capsuleCenterTimer: Timer?
    private var mirrors: [CGDirectDisplayID: NotchMirror] = [:]
    /// Displays in full screen, a Space or an app's own, read as it changes.
    private var fullscreenDisplays: Set<CGDirectDisplayID> = []
    /// The part of `fullscreenDisplays` that shows a full-screen Space.
    private var fullscreenSpaceDisplays: Set<CGDirectDisplayID> = []
    /// Copies an app's own full screen hid with motion, so they return with it.
    private var mirrorsHiddenByApp: Set<CGDirectDisplayID> = []
    private var pointerMonitors: [Any] = []
    private var pointerFollowWork: DispatchWorkItem?
    /// How long the pointer stays on another display before the island
    /// follows, so passing over a display edge does not move it.
    private static let pointerFollowDelay: TimeInterval = 0.2

    private init() {
        hotkey.onPress = { [weak self] in self?.toggleFromShortcut() }
    }

    private var hiddenUntilHover: Bool {
        !hiddenInFullscreen && UserDefaults.standard.bool(forKey: DefaultsKey.notchHideUntilHover)
            && UserDefaults.standard.bool(forKey: DefaultsKey.notchOpenOnHover)
            && !expanded && !peeking && !dragPlaceholder && captureControls == nil
            // Set to show activity, it comes into sight while one runs or a
            // notice shows. Closed beside a simulated cutout with no room
            // from the menus, it draws no activity, so it keeps waiting for
            // the pointer to reach its place.
            && !(NotchSupport.hiddenShowsActivity() && (notice != nil
                || compactActivity != nil && (geometry.isNotched || geometry.compactSideRoom != nil)))
    }

    /// The floating style, closed, with no activity, notice or resting
    /// content of its own below the menu bar.
    private var floatsAtRestBelowMenuBar: Bool {
        geometry.floatsBelowMenuBar && !hiddenInFullscreen && !expanded && !peeking && notice == nil
            && !dragPlaceholder && captureControls == nil && compactActivity == nil && departingMusic == nil
            && idleContent == .none && restingCenterText == nil
    }

    /// The center reading a capsule rests with when it has nothing else to
    /// rest with, beside the companion when it shows.
    var restingCenterText: String? {
        guard geometry.floats, compactActivity == nil, idleContent == .none else { return nil }
        return capsuleCenterText
    }

    /// At rest beside the companion, a playing song's reading gives way to
    /// the visualizer once the song has been named, as the music strip's does.
    var restingVisualizes: Bool {
        guard restingCenterText != nil, NotchCapsuleCenter.current() == .song,
              NowPlayingService.shared.playback?.isPlaying == true else { return false }
        return NotchMusicVisualizerSupport.shows(
            mode: .current(), named: capsuleMusicTitleShown, playing: true,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    /// A capsule at rest: bare, or as wide as its center reading or the visualizer.
    private func restingCapsuleSize(on geometry: NotchGeometry) -> CGSize {
        guard let text = restingCenterText else {
            if mascotShows(on: geometry) || mascotFriendAtHome {
                let track = mascotCapsuleTrack(width: geometry.collapsed.width, on: geometry)
                let inset = NotchMascotSupport.capsulePairInset(geometry)
                let pairFloor = (inset + track.size / 2) * 2 + track.size + 16
                // The mascots may widen a bare pill so both sit at its ends, but
                // never past the camera housing — a length set by hand still holds.
                let base = geometry.restingSize(showsContent: false)
                return CGSize(width: min(max(base.width, pairFloor), geometry.cameraWidth), height: base.height)
            }
            return geometry.restingSize(showsContent: false)
        }
        return NotchCapsuleLayout.restingCenterSurface(text: text, companion: mascotShows(on: geometry),
                                                       friend: mascotFriendAtHome,
                                                       visualizer: restingVisualizes, geometry: geometry)
    }

    /// Nothing at all to show, not even the companion: nothing is drawn, and
    /// a thin strip under the menu bar stands in for the island.
    private var floatsWithNothingToShow: Bool {
        floatsAtRestBelowMenuBar && !mascotShows(on: geometry) && !mascotFriendRests(on: geometry)
    }

    /// The companion alone at rest below the menu bar, with no surface under it.
    private var floatsWithCompanionOnly: Bool {
        floatsAtRestBelowMenuBar && (mascotShows(on: geometry) || mascotFriendRests(on: geometry))
    }

    /// The empty floating island stays off screen until the pointer reaches its strip.
    private var floatingRestHidden: Bool { floatsWithNothingToShow && !inside }

    /// Whether a screen point is over the closed island for hovering: its
    /// surface, or for an empty floating island, the strip under the bar.
    private func restingHoverContains(_ point: CGPoint) -> Bool {
        if watchesHiddenHover { return geometry.contains(point, in: geometry.collapsed) }
        if floatsWithNothingToShow || floatsWithCompanionOnly,
           geometry.floatingHoverStrip?.contains(point) == true { return true }
        return geometry.contains(point, in: surfaceSize)
    }

    /// Full screen keeps a clickable black cutout until the user opens it.
    var fullscreenCompact: Bool {
        hiddenInFullscreen && !expanded && !peeking
    }

    /// A simulated cutout covers no camera, so in full screen it stays out
    /// of the picture until the configured hover or a shortcut opens it.
    private var hiddenAtRestInFullscreen: Bool {
        fullscreenCompact && !geometry.isNotched
    }

    /// Full-screen hover is opt-in independently of the opening mode used
    /// on the desktop. Hiding full-screen content alone never enables it.
    private var hoverOpeningEnabled: Bool {
        hiddenInFullscreen ? UserDefaults.standard.bool(forKey: DefaultsKey.notchHoverInFullscreen)
            : UserDefaults.standard.bool(forKey: DefaultsKey.notchOpenOnHover)
    }

    private var closesAfterClick: Bool {
        !UserDefaults.standard.bool(forKey: DefaultsKey.notchOpenOnHover)
            && UserDefaults.standard.bool(forKey: DefaultsKey.notchCloseOnPointerExit)
    }

    /// Out of sight at rest, the island has no window for the pointer to
    /// enter, so hover follows the pointer over its place instead.
    private var watchesHiddenHover: Bool {
        hiddenUntilHover || (hiddenAtRestInFullscreen && !dragPlaceholder && captureControls == nil
            && hoverOpeningEnabled)
    }

    /// A Mac without a battery has no charge to show, so a saved battery
    /// choice rests empty there; playing music still shows as before.
    var idleContent: NotchIdleContent {
        let content = NotchSupport.visibleIdleContent(isPlaying: !awaitsTrackNotice && NowPlayingService.shared.playback?.isPlaying == true)
        return content == .battery && !PowerSampler.hasInternalBattery ? .none : content
    }

    /// The companion as the island last synced its preferences. The views
    /// read this rather than the live preference, so switching it off takes
    /// it away only once its farewell is set up, with no frame between where
    /// it is simply gone.
    var mascotOn: Bool { mascotWasEnabled ?? false }

    /// The camera side it rests on, as the island last synced it, so a side
    /// changed in Settings moves it only together with the stroll across.
    var mascotSide: NotchMascotSide { mascotSideAtSync ?? NotchMascotSupport.side() }

    /// The companion rests in the closed island when nothing else is there,
    /// unless it hides in the island.
    var mascotAtRest: Bool { mascotOn && idleContent == .none && !mascotInBar && !mascotOnDesktop && !mascotTucked }

    /// The face it keeps at rest: wide awake while Keep Awake holds the Mac up.
    var mascotRestingMood: NotchMascotMood { KeepAwakeManager.shared.isActive ? .alert : .idle }

    /// Whether the closed island on `geometry` draws the companion: resting,
    /// or strolling through, where its wings fit beside the camera. A capsule
    /// holds it inside, as it holds the charge.
    func mascotShows(on geometry: NotchGeometry) -> Bool {
        // Resting means the island has no live activity to occupy its place.
        // Visits remain visible over content as intentional, temporary reactions.
        // A companion whose desktop self is still out never shows here, even
        // if a flag and the window ever disagree.
        (mascotRestsInView || mascotVisit != nil) && (geometry.floats || geometry.restingWingWidth > 0)
            && !mascotDesktop.isOut
    }

    /// The friend that lives with it, while it is in the island.
    var mascotFriendLook: NotchMascotLook? {
        mascotFriendOut || mascotFriend.isOut ? nil : NotchMascotSupport.desktopFriend()
    }

    /// A friend picked, at home and free to rest in the closed island,
    /// wherever the island finds it room.
    private var mascotFriendAtHome: Bool {
        mascotOn && idleContent == .none && !mascotInBar && !mascotTucked && mascotFriendLook != nil
    }

    /// Whether the closed island on `geometry` keeps the friend: in the wing
    /// on the camera's other side, or at a capsule's other end, beyond what
    /// the capsule reads in its middle.
    func mascotFriendRests(on geometry: NotchGeometry) -> Bool {
        guard mascotFriendAtHome else { return false }
        if geometry.floats { return mascotCapsulePair(on: geometry) != nil }
        return geometry.restingWingWidth > 0
    }

    /// The companion and its friend at a resting capsule's two ends on
    /// `geometry`, with a friend picked, around whatever the middle reads.
    func mascotCapsulePair(on geometry: NotchGeometry) -> (companion: NotchMascotTrack, friend: NotchMascotTrack)? {
        guard geometry.floats, NotchMascotSupport.desktopFriend() != nil else { return nil }
        return NotchMascotSupport.capsulePair(mascotCapsuleTrack(width: restingCapsuleSize(on: geometry).width,
                                                                 on: geometry),
                                              inset: NotchMascotSupport.capsulePairInset(geometry), side: mascotSide)
    }

    /// A resting capsule's track `width` wide on `geometry`.
    func mascotCapsuleTrack(width: CGFloat, on geometry: NotchGeometry) -> NotchMascotTrack {
        NotchMascotSupport.track(stripWidth: width, stripHeight: geometry.stripHeight, wing: 0, cameraWidth: 0,
                                 floats: true, bodyHeight: geometry.stripBodyHeight)
    }

    /// The friend steps out of sight while the companion walks over its
    /// wing, or anywhere through a capsule.
    var mascotFriendSteppedAside: Bool {
        guard let visit = mascotVisit else { return false }
        return geometry.floats || visit.kind.crossesTheIsland
    }

    /// Where the friend rests in the closed island on `geometry`.
    func mascotFriendTrack(on geometry: NotchGeometry) -> NotchMascotTrack {
        if let pair = mascotCapsulePair(on: geometry) { return pair.friend }
        return NotchMascotSupport.track(stripWidth: geometry.collapsed.width, stripHeight: geometry.stripHeight,
                                        wing: geometry.restingWingWidth, cameraWidth: geometry.cameraWidth,
                                        floats: false, bodyHeight: geometry.stripBodyHeight, side: mascotSide.other)
    }

    /// The companion needs the menu bar measured to know where its wings fit.
    private var mascotWantsRoom: Bool { NotchMascotSupport.isEnabled() }

    var hasTimerActivity: Bool {
        NotchTimerSupport.showsActivity(NotchTimerService.shared.session)
    }

    var hasWatchActivity: Bool {
        NotchWatchSupport.isEnabled() && NotchWatchService.shared.isActive
    }

    var hasDownloadActivity: Bool {
        NotchSupport.routes(.download)
            && NotchDownloadService.shared.items.contains { $0.active && !$0.completed }
    }

    var hasMusicActivity: Bool {
        let playback = NowPlayingService.shared.playback
        // A song paused from the strip's button counts as playing while the pointer stays.
        let held = playback.map { musicStripHolds(context: $0.commandContext, player: $0.track.appPID) } ?? false
        return NotchSupport.showsMusicActivity(isPlaying: held || playback?.isPlaying == true)
    }

    var hasAgentActivity: Bool {
        NotchAgentSupport.showsLiveActivity() && !AgentUsageService.shared.snapshot.live.isEmpty
    }

    var hasCalendarActivity: Bool {
        let calendar = NotchCalendarService.shared
        guard let countdown = calendar.countdown,
              NotchCalendarSupport.follows(countdown, chosen: calendar.isChosen(countdown.event))
        else { return false }
        return countdown.isShown(at: Date(), leadTime: calendar.countdownLeadTime,
                                 joinsThroughEnd: NotchCalendarSupport.showsJoinButton())
    }

    var hasKeepAwakeActivity: Bool {
        NotchKeepAwakeSupport.showsActivity() && KeepAwakeManager.shared.isActive
    }

    var compactActivity: NotchCompactActivity? {
        // A new song waiting for its notice is not drawn yet.
        activitySelection.current(available: awaitsTrackNotice ? compactActivities.filter { $0 != .music } : compactActivities)
    }

    var compactActivities: [NotchCompactActivity] {
        NotchSupport.compactActivities(timer: hasTimerActivity, watch: hasWatchActivity, downloads: hasDownloadActivity,
                                      agents: hasAgentActivity, calendar: hasCalendarActivity,
                                      music: hasMusicActivity, keepAwake: hasKeepAwakeActivity)
    }

    var showsCompactActivityPicker: Bool {
        (inside || activityPickerMenuOpen) && !hiddenInFullscreen && !hiddenUntilHover && !expanded && !peeking
            && !dragPlaceholder && notice == nil && captureControls == nil
            && compactActivities.count > 1
    }

    var compactActivityPickerLayout: NotchActivityPickerLayout {
        let activities = compactActivities
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let labelWidth = activities.map {
            ($0.title(L10n.shared.language) as NSString).size(withAttributes: [.font: font]).width
        }.max() ?? 0
        let combinations = compactActivityCombinations
        let sizes = activities.map { compactStripSize(for: $0) }
            + combinations.map { compactStripSize(for: $0.primary, companion: $0.companion) }
        // Switching the chosen strip must not move the buttons under the pointer.
        let strip = CGSize(width: sizes.map(\.width).max() ?? geometry.cameraWidth,
                           height: sizes.map(\.height).max() ?? geometry.stripHeight)
        return NotchActivityPickerLayout(count: activities.count, labelWidth: labelWidth,
                                         stripSize: strip, screenWidth: geometry.screen.width,
                                         hasCombinations: !combinations.isEmpty)
    }

    func selectCompactActivity(_ activity: NotchCompactActivity) {
        guard compactActivities.contains(activity) else { return }
        hoverWork?.cancel(); hoverWork = nil
        switchCompactSelection {
            activitySelection.select(activity, available: compactActivities)
        }
    }

    /// The picker keeps its size whatever is chosen, so the choice moves inside
    /// the surface, the highlight sliding and the strip changing in place,
    /// instead of the whole content fading through the host.
    private func switchCompactSelection(_ change: () -> Void) {
        let animation: Animation? = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ? nil : .smooth(duration: 0.26)
        withAnimation(animation) {
            objectWillChange.send()
            change()
        }
        // A song chosen away is not music disappearing, which the host would
        // fade out through the whole picker as another activity takes its place.
        presentedMusic = nil
        refreshPresentation()
    }

    func selectCompactCombination(_ combination: NotchActivityCombination) {
        let companions = compactCompanions(of: combination.primary)
        guard companions.contains(combination.companion) else { return }
        hoverWork?.cancel(); hoverWork = nil
        switchCompactSelection {
            activitySelection.select(combination.primary, companion: combination.companion,
                                     available: compactActivities, companions: companions)
        }
    }

    /// The pairs `primary` supports now.
    func compactCompanions(of primary: NotchCompactActivity) -> [NotchCompactActivity] {
        NotchSupport.compactCompanions(of: primary, timer: hasTimerActivity,
                                       running: NotchTimerService.shared.session.isRunning,
                                       downloads: hasDownloadActivity, agents: hasAgentActivity,
                                       calendar: hasCalendarActivity, music: hasMusicActivity)
    }

    /// Every pair the picker offers, in the activities' own order.
    var compactActivityCombinations: [NotchActivityCombination] {
        compactActivities.flatMap { primary in
            compactCompanions(of: primary).map { NotchActivityCombination(primary: primary, companion: $0) }
        }
    }

    /// A single activity never borrows another activity's wing implicitly.
    var compactCompanion: NotchCompactActivity? {
        guard let activity = compactActivity, activity == activitySelection.preferred else { return nil }
        return activitySelection.companion(available: compactCompanions(of: activity))
    }

    private var compactActivityIsVisible: Bool {
        !fullscreenCompact && !expanded && !peeking && !dragPlaceholder && notice == nil && captureControls == nil
            && compactActivity != nil
    }

    private var compactMusicIsVisible: Bool { compactActivityIsVisible && compactActivity == .music }

    /// A new song's notice covers the music strip but still answers a
    /// sideways swipe, so skipping through songs need not wait for it to go.
    private var noticeIsTrackInfo: Bool {
        guard let notice else { return false }
        return notice.event == .track
    }

    /// The song the closed island drew at its last refresh, for the frames
    /// between the music stopping and the refresh that lets it depart. The
    /// view reads playback live, so it kept drawing what rests under the
    /// song for that frame: the companion flashed there.
    var lingeringMusic: NotchCompactMusicSnapshot? {
        guard let presentedMusic, departingMusic == nil, compactActivity == nil, !expanded, !peeking,
              notice == nil, !dragPlaceholder, captureControls == nil else { return nil }
        return heldMusic ?? presentedMusic
    }

    var compactActivityGeometry: NotchGeometry {
        compactGeometry(for: compactActivity, companion: compactCompanion)
    }

    /// On the island's own display unless `base` is another display's.
    private func compactGeometry(for activity: NotchCompactActivity?, companion: NotchCompactActivity? = nil,
                                 base: NotchGeometry? = nil) -> NotchGeometry {
        var geometry = base ?? self.geometry
        if base == nil, showsCompactActivityPicker {
            let room = max(0, (geometry.screen.width - 24 - NotchActivityPickerLayout.horizontalInset * 2
                               - geometry.cameraWidth) / 2)
            geometry.compactSideRoom = min(geometry.compactSideRoom ?? 0, room)
        }
        switch activity {
        case .music: return geometry.compactMusicGeometry
        case .timer:
            return geometry.compactTimerGeometry(showsDownloads: companion == .downloads,
                                                 wing: timerStripWing(for: companion, in: geometry))
        case .downloads:
            let name = NotchDownloadService.shared.items.first { $0.active && !$0.completed }?.name
            return geometry.compactDownloadGeometry(wing: NotchDownloadSupport.compactWing(for: name, in: geometry))
        case .agents: return geometry.compactAgentGeometry(wing: agentStripWing(in: geometry))
        case .watch: return geometry.compactWatchGeometry(wing: watchStripWing(in: geometry))
        case .calendar:
            let showsJoin = calendarStripShowsJoin
            let wing = calendarStripWing(for: companion, in: geometry, showsJoin: showsJoin)
            return geometry.compactCalendarGeometry(wing: wing, paired: companion != nil, showsJoin: showsJoin)
        // Its reading is a countdown like the timer's, so it takes the timer's wings.
        case .keepAwake: return geometry.compactTimerGeometry(showsDownloads: false, wing: keepAwakeStripWing(in: geometry))
        default: return geometry
        }
    }

    /// The wider side: the eye at the left end, or the reading, or the
    /// area's own picture when it has no text, with air beside the camera.
    private func watchStripWing(in geometry: NotchGeometry) -> CGFloat {
        let provisional = geometry.compactWatchGeometry(wing: NotchWatchSupport.stripWingRange.lowerBound)
        let watch = NotchWatchService.shared
        let size = NotchTimerSupport.stripTextSize(height: provisional.compactActivityContentHeight)
        let reading = watch.showsThumbnail ? NotchWatchSupport.thumbnailWidth
            : (watch.headline as NSString).size(withAttributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .medium)
            ]).width.rounded(.up)
        let inset = provisional.compactActivityEdgeInset(boxHeight: size * 0.72, radius: 0)
        return reading + inset + NotchTimerSupport.stripCameraGap
    }

    private func keepAwakeStripWing(in geometry: NotchGeometry) -> CGFloat {
        NotchKeepAwakeSupport.stripWing(until: KeepAwakeManager.shared.endDate, now: Date(),
                                        locale: Locale(identifier: L10n.shared.language.rawValue), in: geometry)
    }

    private var calendarStripShowsJoin: Bool {
        NotchCalendarSupport.showsJoinButton(for: NotchCalendarService.shared.countdown)
    }

    /// The wider of the two sides, measured with the strip's fonts and its
    /// clearance from the curve: alone, the event's title or its clock and
    /// the time beside it; paired, the event's dot and clock or the mark of
    /// what shares the island, with air beside the camera.
    private func calendarStripWing(for companion: NotchCompactActivity?, in geometry: NotchGeometry,
                                   showsJoin: Bool) -> CGFloat {
        guard let countdown = NotchCalendarService.shared.countdown else {
            return NotchGeometry.calendarWingRange.upperBound
        }
        // Measured at the narrowest wing the strip may take.
        let provisional = geometry.compactCalendarGeometry(wing: 0, paired: companion != nil, showsJoin: showsJoin)
        let inset = provisional.compactActivityEdgeInset(boxHeight: 9, radius: 0)
        if let companion {
            let join = showsJoin
                ? NotchCalendarSupport.stripJoinSpacing + NotchCalendarSupport.stripJoinWidth
                : 0
            let sides = max(inset + calendarClockWidth + join, companionMarkWidth(companion, in: provisional))
                + NotchTimerSupport.stripCameraGap
            // A download keeps room for its percentage, as beside a timer.
            return companion == .downloads ? max(80, sides) : sides
        }
        func width(_ text: String, _ font: NSFont) -> CGFloat {
            (text as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
        }
        let language = L10n.shared.language
        let trimmed = countdown.event.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmed.isEmpty ? FeatureStrings.notchCalendar(language).untitled : trimmed
        let titleSide = NotchCalendarSupport.stripDotWidth + NotchCalendarSupport.stripTitleSpacing
            + width(title, .systemFont(ofSize: 11, weight: .semibold))
        // The widest clock the selected lead can show, so the island keeps its size
        // while the minutes count down.
        let clockSide = width(calendarClockShape, .monospacedDigitSystemFont(ofSize: 13, weight: .medium))
            + NotchCalendarSupport.stripClockSpacing
            + width(NotchCalendarSupport.timeText(countdown, locale: language.formattingLocale()),
                    .monospacedDigitSystemFont(ofSize: 11, weight: .medium))
        let joinSide = showsJoin
            ? NotchCalendarSupport.stripJoinSpacing + NotchCalendarSupport.stripJoinWidth
            : 0
        return inset + max(titleSide, clockSide + joinSide)
    }

    /// The wider of the two sides, the timer's reading or what shares the
    /// island with it, drawn as the strip draws them, with the clearance
    /// from the silhouette's curve and air beside the camera.
    private func timerStripWing(for companion: NotchCompactActivity?, in geometry: NotchGeometry) -> CGFloat {
        let provisional = geometry.compactTimerGeometry(showsDownloads: false,
                                                        wing: NotchTimerSupport.stripWingRange.lowerBound)
        let height = provisional.compactActivityContentHeight
        let timer = NotchTimerService.shared
        let size = NotchTimerSupport.stripTextSize(height: height)
        let text = NotchTimerSupport.compactText(for: timer.session, at: timer.now,
                                                 locale: Locale(identifier: L10n.shared.language.rawValue))
        let reading = (NotchAgentSupport.readingShape(text) as NSString).size(withAttributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .medium)
        ]).width.rounded(.up) + provisional.compactActivityEdgeInset(boxHeight: size * 0.72, radius: 0)
        return max(reading, companionMarkWidth(companion, in: provisional)) + NotchTimerSupport.stripCameraGap
    }

    /// The width of the mark at a strip's left end, the timer's own without a
    /// companion, drawn as `NotchCompanionMark` draws it, with its clearance
    /// from the silhouette's curve.
    private func companionMarkWidth(_ companion: NotchCompactActivity?, in provisional: NotchGeometry) -> CGFloat {
        let height = provisional.compactActivityContentHeight
        switch companion {
        case .music:
            return provisional.compactMusicArtworkSide + provisional.compactMusicArtworkInset
        case .agents:
            let working = Set(AgentUsageService.shared.snapshot.live.map(\.provider)).count
            let side = NotchTimerSupport.stripAgentMarkSize(height: height, working: working)
            return CGFloat(max(1, working)) * (side * 1.45 + 1) + CGFloat(max(0, working - 1))
                + provisional.compactActivityEdgeInset(boxHeight: side + 4, radius: (side + 4) / 2)
        case .calendar:
            return provisional.compactActivityEdgeInset(boxHeight: 9, radius: 0) + calendarClockWidth
        default:
            // Every mark the strip shows is about a square of its point size.
            let side = NotchTimerSupport.stripIconSize(height: height)
            return side + provisional.compactActivityEdgeInset(boxHeight: side, radius: side / 2)
        }
    }

    private var calendarClockShape: String {
        NotchCalendarSupport.countdownShape(leadTime: NotchCalendarService.shared.countdownLeadTime)
    }

    /// An event's dot and the widest clock its selected lead can show, so the island
    /// keeps its size while the minutes count down.
    private var calendarClockWidth: CGFloat {
        NotchCalendarSupport.stripDotWidth + NotchCalendarSupport.stripClockSpacing
            + (calendarClockShape as NSString).size(withAttributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
            ]).width.rounded(.up)
    }

    /// The wider of the two sides, the reading or the working agents' marks,
    /// with the clearance from the silhouette's curve that the strip keeps
    /// and air beside the camera.
    private func agentStripWing(in geometry: NotchGeometry) -> CGFloat {
        let provisional = geometry.compactAgentGeometry(wing: NotchAgentSupport.stripWingRange.lowerBound)
        let size = NotchAgentSupport.stripTextSize(height: provisional.compactActivityContentHeight)
        let shape = NotchAgentSupport.readingShape(NotchAgentSupport.stripReading(
            AgentUsageService.shared.snapshot, readout: NotchAgentSupport.readout(),
            display: NotchAgentSupport.limitDisplay(), focus: NotchAgentSupport.limitFocus(), now: Date()))
        let width = (shape as NSString).size(withAttributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .medium)
        ]).width
        let reading = width.rounded(.up) + provisional.compactActivityEdgeInset(boxHeight: size * 0.72, radius: 0)
        // The marks on the other side, drawn as the strip draws them: two
        // working agents share a smaller size, each in a frame wider than it.
        let working = Set(AgentUsageService.shared.snapshot.live.map(\.provider)).count
        let mark = CGFloat(working > 1 ? 11 : 14)
        let frame = mark * 1.45 + 1
        let marks = CGFloat(max(1, working)) * frame + CGFloat(max(0, working - 1))
            + provisional.compactActivityEdgeInset(boxHeight: mark + 4, radius: (mark + 4) / 2)
        return max(reading, marks) + NotchAgentSupport.stripCameraGap
    }


    /// The open island, with the row a level reading takes below the page
    /// while it shows there.
    var expandedSize: CGSize {
        expandedSize(for: pageExpandedSize)
    }

    func expandedSize(for page: CGSize) -> CGSize {
        var size = page
        size.height += NotchLayout.levelRowHeight(shown: levelRowVisible, event: notice?.event, hasLevel: notice?.level != nil,
                                                  pageHeight: page.height, limit: levelRowLimit)
        return size
    }

    /// Whether the island can grow by a level row within the display and a
    /// custom height, as the page itself does. Where it cannot, the reading
    /// keeps the top row and the page keeps its size.
    func levelRowFits(pageHeight: CGFloat) -> Bool {
        NotchLayout.levelRowFits(pageHeight: pageHeight, limit: levelRowLimit)
    }

    /// The display, or a custom height, bounds the open island.
    private var levelRowLimit: CGFloat {
        let limit = geometry.screen.height - 48 - geometry.quickAccessBottomInset
        return geometry.layout == .custom ? min(limit, geometry.customHeight) : limit
    }

    var pageExpandedSize: CGSize {
        if showingSections {
            return geometry.sectionPickerSize(count: filteredSections.count)
        }
        let musicExtras = NotchLyricsSupport.isEnabled() || NotchQueueSupport.isEnabled()
        let launcher = QuickLauncherService.shared
        return pageSize(in: expandedGeometry, module: showingAppPanel ? .tools : selected,
                        detail: selectedMetric != nil, panel: showingAppPanel,
                        detailHeight: nil,
                        musicExtraHeight: musicExtras && musicDetailVisible ? geometry.musicExtrasHeight : 0,
                        fileMediaHeight: !choosingFileDropDestination && AppFeature.mediaTools.isAvailable
                            && NotchFileToolsService.shared.mediaPresented ? NotchFileToolsService.shared.mediaContentHeight : nil,
                        toolCount: launcher.isEditing || launcher.activeUtility != nil ? nil : launcher.visibleItems.count,
                        capturePreviewHeight: captureContent == nil ? nil : captureContentHeight)
    }

    /// The open island as Settings previews a section: at rest, with no
    /// detail, app panel, capture or media editor in front of the page.
    func previewSize(for module: NotchModule) -> CGSize {
        pageSize(in: previewGeometry(for: module), module: module, detail: false, panel: false, detailHeight: nil, musicExtraHeight: 0,
                 fileMediaHeight: nil, toolCount: QuickLauncherService.shared.visibleItems.count, capturePreviewHeight: nil)
    }

    /// The island around a previewed section, whose title sits beside the
    /// camera only where the island's would.
    func previewGeometry(for module: NotchModule) -> NotchGeometry {
        previewGeometry(for: module, sectionsButton: previewShowsSectionsButton)
    }

    private func previewGeometry(for module: NotchModule, sectionsButton: Bool) -> NotchGeometry {
        var result = geometry
        result.headerTitleWidth = NotchLayout.pageTitleWidth(module.title(L10n.shared.language), module: module,
                                                             button: sectionsButton, in: result)
        return result
    }

    /// Settings previews the island while it is off too, when the floating
    /// buttons are not read for it, so a preview reads them as it draws.
    private var previewShowsSectionsButton: Bool {
        !NotchQuickAccessConfiguration.current().actions.contains(.explore)
    }

    /// The tallest island a preview can show: a page that fills the budget,
    /// below the row the widest title may need.
    var previewLargestSize: CGSize {
        let sectionsButton = previewShowsSectionsButton
        var tallest = geometry
        tallest.headerTitleWidth = NotchModule.allCases
            .map { previewGeometry(for: $0, sectionsButton: sectionsButton).headerTitleWidth }.max() ?? 0
        return tallest.expandedSize(module: .calendar)
    }

    private func pageSize(in geometry: NotchGeometry, module: NotchModule, detail: Bool, panel: Bool,
                          detailHeight: CGFloat?, musicExtraHeight: CGFloat, fileMediaHeight: CGFloat?, toolCount: Int?,
                          capturePreviewHeight: CGFloat?) -> CGSize {
        let controls = NotchSupport.controls()
        let sliders = controls.filter(\.isLevel).count
        let shortcuts = controls.filter { !$0.isLevel && $0 != .music }.count
        let musicExtras = NotchLyricsSupport.isEnabled() || NotchQueueSupport.isEnabled()
        return geometry.expandedSize(module: module, detail: detail, panel: panel, detailHeight: detailHeight,
                                     shortcutCount: shortcuts,
                                     sliderCount: sliders, controlsHaveMusic: controls.contains(.music), musicHasContent: NowPlayingService.shared.playback != nil,
                                     musicHasControlsRow: AppFeature.mixer.isAvailable || musicExtras,
                                     musicExtraHeight: musicExtraHeight, fileMediaHeight: fileMediaHeight,
                                     systemCards: NotchSupport.systemCardCount(hasBattery: PowerSampler.hasInternalBattery,
                                                                               fans: 0),
                                     toolCount: toolCount, capturePreviewHeight: capturePreviewHeight,
                                     timerHasSession: NotchTimerService.shared.session.hasSession,
                                     timerMode: NotchTimerService.shared.session.hasSession
                                        ? NotchTimerService.shared.session.mode : NotchTimerSupport.savedMode(),
                                     agentsHeight: module == .agents && !detail && !panel
                                        ? agentsContentHeight(width: geometry.contentWidth) : nil)
    }

    /// The AI page is as tall as the cards it shows; nil while the logs are
    /// first read, when the page fills the island with its progress.
    private func agentsContentHeight(width: CGFloat) -> CGFloat? {
        let usage = AgentUsageService.shared.snapshot
        // Added Codex accounts have cards before, or without, any log.
        let accounts = NotchAgentSupport.showsCodexAccounts() ? CodexProfileLimitsService.shared.states.map(\.id) : []
        let claudeProfile = AgentUsageService.shared.claudeProfile
        let claudeAccount = claudeProfile.isDefault ? nil : claudeProfile.id
        guard usage.loaded || !accounts.isEmpty else { return nil }
        let providers = NotchAgentSupport.pageProviders(snapshot: usage, hasCodexAccounts: !accounts.isEmpty,
                                                        hasClaudeAccount: claudeAccount != nil)
        guard !providers.isEmpty else { return 0 }
        return NotchAgentSupport.contentHeight(NotchAgentSupport.rows(
            NotchAgentSupport.tiles(cards: NotchAgentSupport.cards(), providers: providers, codexAccounts: accounts,
                                    claudeAccount: claudeAccount, snapshot: usage),
            width: width))
    }
    var expandedGeometry: NotchGeometry {
        var result = geometry.forPresentation(expanded: true)
        // Capture editing has a full toolbar whose actions must stay reachable.
        result.requiresFullWidthHeader = selected == .captures && captureActions != nil
            && !showingSections && !showingAppPanel && selectedMetric == nil
        result.headerTitleWidth = headerTitleWidth
        return result
    }
    /// The open header's title and the button before it, as the header draws
    /// them. Choosing a section shows only its search beside the camera, which
    /// takes the room its side leaves.
    private var headerTitleWidth: CGFloat {
        guard !showingSections else { return 0 }
        let detail = showingAppPanel || selectedMetric != nil
        guard detail || modules.isEmpty else {
            return NotchLayout.pageTitleWidth(selected.title(L10n.shared.language), module: selected,
                                              button: headerShowsSectionsButton, in: geometry)
        }
        return NotchLayout.headerTitleWidth(detailTitle, font: NotchLayout.detailTitleFont, button: detail)
    }
    /// Whether the clipboard page's header draws the magnifier after its title,
    /// as `headerTitleWidth` counts it. Where only the title fits beside the
    /// camera, the header's menu offers Search instead.
    var clipboardHeaderShowsSearch: Bool {
        NotchLayout.pageShowsSearch(selected.title(L10n.shared.language), module: selected,
                                    button: headerShowsSectionsButton, in: geometry)
    }
    /// A detail's title, the app panel's, or the island's own with no sections.
    var detailTitle: String {
        if showingAppPanel { return "RyzenStatus" }
        let language = L10n.shared.language
        guard let metric = selectedMetric else { return FeatureStrings.notch(language).title }
        return metric.title(L10n.shared.s)
    }
    var contentSize: CGSize { expandedGeometry.contentSize(for: pageExpandedSize) }
    var usesGlassSurface: Bool {
        // The Command Bar keeps the island black, as its drop is: it changes
        // height with every keystroke, and the glass is drawn a frame behind
        // the shape, which showed rows outside it for that frame.
        (expanded && !showingCommandBar) || peeking || dragPlaceholder || noticeExpanded
            || (captureControls != nil && !captureControlsCollapsed)
    }

    /// The open capture controls, measured with their title's font.
    var captureControlsLayout: NotchCaptureControlsLayout {
        NotchCaptureControlsLayout(
            geometry: geometry,
            titleWidth: NotchCaptureControlsLayout.titleWidth(FeatureStrings.screenshot(L10n.shared.language).screenCaptureTitle),
            capturesAudio: captureControls?.selectedTool.capturesAudio == true)
    }

    var surfaceSize: CGSize {
        if let capsule = capsuleSurfaceSize { return capsule }
        if fullscreenCompact { return geometry.bareCutout }
        if captureControls != nil {
            if captureControlsCollapsed {
                return CGSize(width: geometry.cameraWidth + 56, height: geometry.stripHeight)
            }
            return captureControlsLayout.size
        }
        if expanded { return showingCommandBar ? commandBarSurfaceSize : expandedSize }
        if dragPlaceholder { return CGSize(width: geometry.peek.width, height: geometry.safeContentTop + 66) }
        if let notice {
            guard noticeExpanded else { return geometry.noticeSize(wings: notice.wings(in: geometry)) }
            return geometry.notificationPreviewSize(minimumWidth: notice.minimumPreviewWidth,
                                                    contentHeight: notice.previewContentHeight)
        }
        if peeking { return geometry.peek }
        if showsCompactActivityPicker { return compactActivityPickerLayout.size }
        if compactActivity != nil {
            var resting = compactActivityGeometry.compactActivitySize
            // A strip naming its song reaches further on its cover's side,
            // where the emphasis has the least room.
            let named = namedMusicWings
            if let named { resting.width += named.leading - named.trailing }
            return hoverEmphasized
                ? NotchHoverEmphasis.size(from: resting, geometry: geometry,
                                          reach: named.map { ($0.leading - $0.trailing) / 2 } ?? 0)
                : resting
        }
        let resting = geometry.restingSize(showsContent: idleContent != .none || mascotShows(on: geometry)
                                                          || mascotFriendRests(on: geometry))
        return hoverEmphasized ? NotchHoverEmphasis.size(from: resting, geometry: geometry) : resting
    }

    /// How far the island's centre sits right of the camera's. Only a closed
    /// notice beside a camera, or the music strip naming its song, reaches
    /// further toward its wider side. A capsule runs its strips end to end.
    var surfaceShift: CGFloat {
        guard !geometry.floats, !fullscreenCompact, captureControls == nil, !expanded, !dragPlaceholder else { return 0 }
        if let notice { return noticeExpanded ? 0 : geometry.noticeShift(notice.wings(in: geometry)) }
        return namedMusicWings.map { ($0.trailing - $0.leading) / 2 } ?? 0
    }

    /// The open island around the Command Bar: the bar's width within the
    /// island's margins, and its height below the camera.
    var commandBarSurfaceSize: CGSize {
        let width = max(geometry.cameraWidth + 80, CommandBarView.width + NotchLayout.horizontalInset * 2)
        let height = geometry.safeContentTop + (commandBarHeight ?? CommandBarView.fieldHeight) + NotchLayout.bottomInset
        return CGSize(width: min(geometry.screen.width - 24, width), height: min(geometry.screen.height - 48, height))
    }

    /// A floating capsule's closed strips run from one round end to the
    /// other and are as wide as what they show. Open, peeking or choosing an
    /// activity, it takes the island's own sizes. Nil when the island hangs.
    private var capsuleSurfaceSize: CGSize? {
        guard geometry.floats, !fullscreenCompact, !expanded, !dragPlaceholder else { return nil }
        if captureControls != nil { return captureControlsCollapsed ? NotchCapsuleLayout.captureSurface(geometry: geometry) : nil }
        if let notice { return noticeExpanded ? nil : capsuleNoticeSize(notice) }
        if peeking || showsCompactActivityPicker { return nil }
        // At rest the charge or the allowance fits inside the bare capsule.
        let resting = compactActivity.map { capsuleStripSize(for: $0, companion: compactCompanion) }
            ?? restingCapsuleSize(on: geometry)
        return hoverEmphasized ? NotchHoverEmphasis.size(from: resting, geometry: geometry) : resting
    }

    /// The last banner's capsule. A banner replacing it keeps at least its
    /// width, so a burst of messages does not resize the island with each one.
    private var bannerCapsuleWidth: CGFloat = 0

    private func capsuleNoticeSize(_ notice: NotchNotice) -> CGSize {
        var size = capsuleNoticeSurface(notice)
        guard notice.notification != nil else { return size }
        if notice.minimumWings != .zero { size.width = max(size.width, bannerCapsuleWidth) }
        bannerCapsuleWidth = size.width
        return size
    }

    /// A notice's own capsule, which it keeps while the island closes around it.
    func capsuleNoticeSurface(_ notice: NotchNotice) -> CGSize {
        let layout = NotchCapsuleLayout.self
        guard let content = notice.notification else {
            return layout.surface(content: layout.noticeContent(title: notice.title, detail: notice.detail,
                                                                level: notice.level != nil),
                                  maximum: layout.Maximum.notice, geometry: geometry)
        }
        return layout.surface(content: layout.notificationContent(title: content.compactTitle, message: content.compactDetail,
                                                                 geometry: geometry),
                              maximum: layout.Maximum.notification, geometry: geometry)
    }

    /// The closed strip an activity takes on its own: a capsule as wide as
    /// what it shows, or the hanging strip around the camera.
    func compactStripSize(for activity: NotchCompactActivity, companion: NotchCompactActivity? = nil) -> CGSize {
        geometry.floats ? capsuleStripSize(for: activity, companion: companion)
            : compactGeometry(for: activity, companion: companion).compactActivitySize
    }

    /// Measured from what the capsule's views show, with their own measures,
    /// on the island's display unless `geometry` is another display's.
    private func capsuleStripSize(for activity: NotchCompactActivity, companion: NotchCompactActivity?,
                                  geometry: NotchGeometry? = nil) -> CGSize {
        // Only the island's own capsule is under the pointer. Its copies name a song as it starts.
        let ownDisplay = geometry == nil
        var named = capsuleMusicTitleShown || ownDisplay && musicStripNamesSong
        let geometry = geometry ?? self.geometry
        let layout = NotchCapsuleLayout.self
        let language = L10n.shared.language
        let download = NotchDownloadService.shared.items.first { $0.active && !$0.completed }
        let working = Set(AgentUsageService.shared.snapshot.live.map(\.provider)).count
        switch activity {
        case .music:
            let live = NowPlayingService.shared.playback
            let shown = heldMusic ?? (ownDisplay ? musicStripStandIn(for: live) : nil)
            let playback = shown?.playback ?? live
            // The same choice the strip makes between the name and the bars.
            let mode = NotchMusicVisualizerMode.current()
            let playing = playback?.isPlaying == true
            named = named || NotchMusicVisualizerSupport.namesPaused(mode: mode, playing: playing)
            let visualizes = NotchMusicVisualizerSupport.shows(
                mode: mode, named: named, playing: playing,
                reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            return layout.musicSurface(title: named
                                        ? playback?.track.title ?? FeatureStrings.radialMenu(language).mediaNowPlaying : nil,
                                       center: capsuleCenterText, visualizer: visualizes, geometry: geometry)
        case .timer:
            let timer = NotchTimerService.shared
            return layout.timerSurface(reading: NotchTimerSupport.compactText(for: timer.session, at: timer.now,
                                                                              locale: Locale(identifier: language.rawValue)),
                                       companion: companion, workingAgents: working,
                                       downloadPercent: download?.fraction != nil, geometry: geometry, language: language,
                                       calendarLeadTime: NotchCalendarService.shared.countdownLeadTime)
        case .downloads:
            return layout.downloadSurface(name: download?.name ?? FeatureStrings.notchFiles(language).downloadsTitle,
                                          hasProgress: download?.fraction != nil, geometry: geometry, language: language)
        case .agents:
            let reading = NotchAgentSupport.stripReading(AgentUsageService.shared.snapshot, readout: NotchAgentSupport.readout(),
                                                         display: NotchAgentSupport.limitDisplay(),
                                                         focus: NotchAgentSupport.limitFocus(), now: Date())
            return layout.agentSurface(reading: reading, working: working, geometry: geometry)
        case .calendar:
            guard let countdown = NotchCalendarService.shared.countdown else { return geometry.restingSize(showsContent: false) }
            let showsJoin = NotchCalendarSupport.showsJoinButton(for: countdown)
            if let companion {
                return layout.calendarPairSurface(companion: companion, workingAgents: working,
                                                  downloadPercent: download?.fraction != nil, geometry: geometry,
                                                  language: language, calendarLeadTime: NotchCalendarService.shared.countdownLeadTime,
                                                  showsJoin: showsJoin)
            }
            return layout.calendarSurface(title: layout.calendarTitle(countdown, language: language),
                                          time: NotchCalendarSupport.timeText(countdown, locale: language.formattingLocale()),
                                          geometry: geometry, calendarLeadTime: NotchCalendarService.shared.countdownLeadTime,
                                          showsJoin: showsJoin)
        case .watch:
            let watch = NotchWatchService.shared
            return layout.watchSurface(reading: watch.headline, thumbnail: watch.showsThumbnail, geometry: geometry)
        case .keepAwake:
            let reading = KeepAwakeManager.shared.endDate.map {
                NotchKeepAwakeSupport.compactText(until: $0, now: Date(), locale: Locale(identifier: language.rawValue))
            }
            return layout.keepAwakeSurface(reading: reading, geometry: geometry)
        }
    }

    var presentationWindow: NSPanel? { panel }
    /// User actions can open the island even when automatic full-screen feedback is hidden.
    var acceptsUserInteraction: Bool {
        running && !suspended && panel != nil
            && windowHost?.isConcealedForMissionControl != true
    }
    var acceptsSystemFeedback: Bool {
        acceptsUserInteraction && !hiddenInFullscreen
    }
    var showsSystemFeedback: Bool {
        acceptsSystemFeedback && (!hiddenUntilHover || NotchSupport.hiddenShowsActivity())
    }

    var protectedWindowIDs: Set<CGWindowID> {
        islandWindowIDs.subtracting(captureVisibleWindowIDs)
    }

    var captureVisibleWindowIDs: Set<CGWindowID> {
        ScreenshotCapturePolicy.islandCaptureWindowIDs(
            islandWindowIDs: islandWindowIDs,
            mainWindowID: panel.flatMap { $0.windowNumber > 0 ? CGWindowID($0.windowNumber) : nil },
            showsInCaptures: NotchSupport.showsInCaptures(),
            showsCaptureTool: captureControls != nil || captureID.map(isCaptureVisible(id:)) == true)
    }

    /// The island's window and its copies on other displays, as shown.
    private var islandWindowIDs: Set<CGWindowID> {
        let panels: [NotchPanel?] = [panel] + mirrors.values.map { $0.host.panel }
        return Set(panels.compactMap { panel -> CGWindowID? in
            guard let panel, panel.isVisible, panel.windowNumber > 0 else { return nil }
            return CGWindowID(panel.windowNumber)
        })
    }

    /// Every island window, whatever the "show in captures" preference says.
    /// Watch keeps them all out while it chooses and reads an area, since
    /// what it watches must never be the island itself.
    var captureChromeWindowIDs: Set<CGWindowID> {
        running ? islandWindowIDs : []
    }

    func syncWithPreferences() {
        preferenceSyncWork?.cancel(); preferenceSyncWork = nil
        guard NotchSupport.isEnabled() else { stop(); return }
        if !running {
            running = true
            installObservers()
        }
        syncShortcut()
        if !NotchTimerSupport.isEnabled() { NotchTimerService.shared.stop() }
        // A watch keeps reading while the island is away, as on the lock
        // screen, and says so with a notification if it cannot show itself.
        NotchWatchService.shared.syncWithPreferences()
        // Requested file work can continue while locked, but disabling its
        // feature must still cancel it before presentation resumes.
        NotchFileToolsService.shared.syncWithPreferences()
        if !NotchFileToolsService.shared.offersMediaDrop { endFileDrop() }
        // Paused while the island is away, the section still stops at once
        // when it is turned off.
        if !NotchAgentSupport.isEnabled() { AgentUsageService.shared.stop() }
        guard !suspended else {
            if session.canRunTimer { NotchTimerService.shared.syncWithPreferences() }
            else { NotchTimerService.shared.suspend() }
            NotchLockScreenService.shared.sync(session)
            return
        }
        // Checked before any service starts, so each preference change while
        // the lid is closed does not start and stop them all again.
        guard screenIndex(in: NSScreen.screens) != nil else { withdrawFromMissingScreen(); return }
        // The companion's own life starts only with an island that can show:
        // its slow look, and the cheat listener while the companion is on.
        scheduleMascotIslandPlayTick()
        if NotchMascotSupport.isEnabled() { NotchMascotCheats.shared.start() } else { NotchMascotCheats.shared.stop() }
        refreshModules()
        NotchDownloadService.shared.syncWithPreferences()
        NotchCalendarService.shared.syncWithPreferences()
        NotchLeaveService.shared.syncWithPreferences()
        NotchFocusService.shared.syncWithPreferences()
        NotchNotificationService.shared.syncWithPreferences()
        NotchAudioLevelService.shared.syncWithPreferences()
        NotchHardwareAlertService.shared.start()
        AgentUsageService.shared.syncWithPreferences()
        followsPointer = displayPreference == .pointer || displayPreference == .all
        showsOnAllDisplays = displayPreference == .all
        updateFullscreenDisplays()
        updateScreen()
        syncAppFullscreenMonitoring()
        // After the suspended guard, so a preference change while locked does
        // not restart the timer the teardown stopped, and once the display
        // style and the copies' setting are known.
        syncCapsuleCenter()
        syncPointerFollowing()
        syncGestures()
        NotchTimerService.shared.syncWithPreferences()
        NotchAccessoryService.shared.syncWithPreferences()
        var sigParts: [String] = []
        sigParts.append(contentsOf: NotchEvent.allCases.map { String(NotchSupport.routes($0)) })
        sigParts.append(NotchSupport.idleContent().rawValue)
        sigParts.append(String(NotchSupport.watchesMusicActivity()))
        sigParts.append(String(NotchKeepAwakeSupport.showsActivity()))
        sigParts.append(contentsOf: modules.map(\.rawValue))
        sigParts.append(String(NotchSupport.routesShelf()))
        sigParts.append(String(NotchSupport.revealsShelfDrag()))
        sigParts.append(String(NotchSupport.routesCaptureControls()))
        sigParts.append(String(NotchMascotSupport.isEnabled()))
        let signature = sigParts.joined()
        if signature != settingsSignature {
            settingsSignature = signature
            bindEvents()
            if AppFeature.shelf.isAvailable { ShelfService.shared.syncWithPreferences() }
        }
        if !NotchSupport.routes(.capture), captureContent != nil {
            let fallback = captureFallback
            clearCapture()
            fallback?()
        }
        if captureControls != nil, !NotchSupport.routesCaptureControls() { cancelCaptureControls() }
        syncNoticeWithPreferences()
        syncVisibleConsumers()
        // Turning the companion on or off grows or folds the wings it rests
        // in, in view, as music arriving does, and so does hiding it in the
        // island when idle. Other preferences apply at once.
        let mascotEnabled = NotchMascotSupport.isEnabled()
        let mascotToggled = mascotWasEnabled.map { $0 != mascotEnabled } ?? false
        mascotWasEnabled = mascotEnabled
        let hidingToggled = syncMascotHiding(switchedOn: mascotToggled && mascotEnabled)
        if mascotToggled, !expanded { stageMascotEntrance(arriving: mascotEnabled) }
        // Out on the desktop when that is switched off, it comes back in; with
        // the companion itself switched off, it is simply gone.
        if mascotOnDesktop, !NotchMascotSupport.roamsDesktop() {
            if mascotEnabled { mascotDesktop.goHome() } else { mascotDesktop.dismiss(); mascotOnDesktop = false }
        }
        if !mascotEnabled { dismissMascotFriend() }
        // A colour picked for a figure stays with that figure, wherever it comes out.
        NotchMascotStyleColors.track()
        // Guests come by while the companion may roam the desktop at all.
        mascotGang.sync()
        refreshPresentation(animated: (mascotToggled || hidingToggled) && !expanded)
        syncMascotVisits()
        syncMascotSide()
        // Automatic reactions follow the island and their own switches.
        NotchMascotAutomation.shared.sync(islandRunning: running)
        // Pages read their preferences as they draw, and a change that keeps
        // the island's size publishes nothing else: hiding a control left the
        // open island, and the preview in Settings, as they were. The open
        // island's companion fades in or out where it stands.
        let fade = mascotToggled && expanded && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        withAnimation(fade ? .easeInOut(duration: 0.22) : nil) { objectWillChange.send() }
        if AppFeature.brightness.isAvailable { BrightnessService.shared.syncWithPreferences() }
    }

    /// Like a click on the closed island, the shortcut expands the capture
    /// controls while they are up and otherwise toggles the island. The controls
    /// cover the open page and hold collapsing off, so a plain toggle there
    /// would mark the island open behind them.
    func toggleFromShortcut() {
        guard acceptsUserInteraction else { return }
        if captureControls != nil { expandCaptureControls(); return }
        toggle()
    }

    /// Registered whenever the island runs, including while it is away, so the
    /// shortcut's state does not flicker with the lid or the lock screen;
    /// `open` already refuses while the island is suspended. Any defaults write
    /// syncs again, so it also waits while another shortcut field is recording,
    /// as the window layout keys do.
    private func syncShortcut() {
        let shortcut = GlobalShortcut.saved(for: DefaultsKey.notchShortcut, fallback: .notchDefault)
        let failed = !hotkey.sync(enabled: NotchSupport.holdsShortcut() && !ShortcutCapture.isCapturing,
                                  shortcut: shortcut, storageKey: DefaultsKey.notchShortcut)
        if failed != shortcutRegistrationFailed { shortcutRegistrationFailed = failed }
    }

    private func refreshModules() {
        let updated = NotchSupport.modules()
        if modules != updated { modules = updated }
        let selection = modules.contains(selected) ? selected : modules.first ?? .controls
        if selected != selection { selected = selection }
        if let selectedMetric, !metricIsAvailable(selectedMetric) { self.selectedMetric = nil }
    }

    private func metricIsAvailable(_ metric: MetricDetailKind) -> Bool {
        MenuBarMetric.allCases.contains { $0.detailKind == metric && $0.feature.isAvailable }
    }

    func stop(restoreCapture: Bool = true) {
        preferenceSyncWork?.cancel(); preferenceSyncWork = nil
        NotchMascotCheats.shared.stop()
        NotchLyricsImporter.shared.cancel()
        hotkey.unregister()
        if shortcutRegistrationFailed { shortcutRegistrationFailed = false }
        NotchFileToolsService.shared.stop()
        AgentUsageService.shared.stop()
        guard running else { return }
        running = false
        mascotIslandPlayTick?.cancel(); mascotIslandPlayTick = nil
        endMascotIslandPlay()
        NotchMascotAutomation.shared.sync(islandRunning: false)
        NotchTimerService.shared.stop()
        NotchAccessoryService.shared.stop()
        NotchWatchService.shared.stop()
        NotchHardwareAlertService.shared.stop()
        let cancelCapture = captureControlsCancel
        endCaptureControls()
        cancelCapture?()
        let fallback = restoreCapture ? captureFallback : captureClose
        clearCapture()
        tearDownPresentation()
        NotchLockScreenService.shared.close()
        observers.forEach { $0.0.removeObserver($0.1) }
        observers.removeAll()
        if let token = ownSwitchObserver {
            InputSourceBorrow.stopObservingSwitches(token)
            ownSwitchObserver = nil
        }
        powerOffRecovery?.cancel(); powerOffRecovery = nil
        session = NotchSessionState()
        if AppFeature.brightness.isAvailable { BrightnessService.shared.syncWithPreferences() }
        if AppFeature.shelf.isAvailable { ShelfService.shared.syncWithPreferences() }
        fallback?()
    }

    private func tearDownPresentation() {
        suspendMascotLife()
        cancelRelocation()
        screenRefreshWork?.cancel(); screenRefreshWork = nil
        stopAppFullscreenMonitoring()
        nextMascotVisitWork?.cancel(); nextMascotVisitWork = nil
        mascotVisitWork?.cancel(); mascotVisitWork = nil
        mascotStepBackWork?.cancel(); mascotStepBackWork = nil
        mascotVisit = nil
        // Hiding when idle counts its quiet while again once the island is back.
        mascotTuckWork?.cancel(); mascotTuckWork = nil
        mascotStepsAside = false
        mascotInBar = false
        if mascotOnDesktop {
            mascotDesktop.dismiss()
            mascotOnDesktop = false
        }
        dismissMascotFriend()
        mascotGang.dismissGuests()
        mascotGang.sync()
        commandBarHeight = nil
        if showingCommandBar {
            showingCommandBar = false
            commandBarDidClose()
        }
        captureControlsWork?.cancel(); captureControlsWork = nil
        musicDetailVisible = false
        levelRowVisible = false
        pageLayers.removeAll()
        clipboardPinnedOnly = false
        panel?.handleScroll = nil
        gesture = NotchGestureSupport()
        pullWatchdog?.cancel(); pullWatchdog = nil
        sectionScroll = NotchSectionScroll()
        stopMenuSpaceMonitoring()
        stopHostedStatusMonitoring()
        menuSpaceRoom = nil
        geometry.compactSideRoom = nil
        hoverWork?.cancel(); hoverWork = nil
        noticeWork?.cancel(); noticeWork = nil
        endDeparture()
        finishMusicDeparture()
        presentedMusic = nil
        trackWork?.cancel(); trackWork = nil
        heldMusic = nil
        awaitsTrackNotice = false
        subscriptions.removeAll()
        stopPower()
        NowPlayingService.shared.stopIslandFeed()
        NotchAudioLevelService.shared.stop()
        CameraPreviewService.shared.hideEmbedded()
        NotchAccessoryService.shared.suspend()
        NotchDownloadService.shared.stop()
        NotchCalendarService.shared.stop()
        NotchLeaveService.shared.stop()
        NotchFocusService.shared.stop()
        NotchNotificationService.shared.stop()
        // Alerts the island cannot show are not evaluated at all while away;
        // the preference sync starts them again after the suspended guard.
        NotchHardwareAlertService.shared.stop()
        blurBackdrop.hide()
        AgentUsageService.shared.pause()
        settingsSignature = ""
        expanded = false
        peeking = false
        dragPlaceholder = false
        endFileDrop()
        fileInteractionActive = false
        heldDrag = false
        shelfDragExitWork?.cancel(); shelfDragExitWork = nil
        selectedMetric = nil
        pinned = false
        notice = nil
        noticeExpanded = false
        showingAppPanel = false
        showingSections = false
        sectionQuery = ""
        highlightedSection = nil
        sectionRow = 0
        inside = false
        _ = endMusicStripHover(leaving: true)
        endMusicStripRequest()
        calendarJoinHovered = false
        hoverEmphasized = false
        activitySelection = NotchActivitySelection()
        activityPickerMenuOpen = false
        hoverState = NotchHoverState()
        openedByHover = false
        removeEventMonitors()
        removeScreenEdgeClickMonitors()
        removeCaptureControlsClickThrough()
        removeHiddenHoverMonitors()
        removeHoverExitMonitors()
        removeStatusItemPointerMonitors()
        removePointerMonitors()
        releaseMonitor()
        musicTitleWork?.cancel(); musicTitleWork = nil
        capsuleMusicTitleShown = false
        capsuleCenterTimer?.invalidate(); capsuleCenterTimer = nil
        capsuleCenterText = nil
        mascotPerch.hide(animated: false)
        mascotFriendPerch.hide(animated: false)
        closeMirrors()
        blurBackdrop.hide()
        windowHost?.close()
        windowHost = nil
        // Shown again, an island that follows the pointer starts on its display.
        displayID = nil
        syncPanelKey()
        hiddenInFullscreen = false
        hiddenByFullscreenSpace = false
    }

    /// Opening without a page shows what the closed island is already
    /// presenting: a mirrored banner, or an activity unless the user turned
    /// that off. Otherwise the reopening preference decides.
    var reopeningDestination: (module: NotchModule, appPanel: Bool, sections: Bool) {
        if !expanded {
            let opensActivity = UserDefaults.standard.object(forKey: DefaultsKey.notchOpensActivity) as? Bool ?? true
            let activity = notice?.notificationID != nil ? NotchModule.notifications
                : opensActivity ? compactActivity?.module : nil
            if let activity, modules.contains(activity) { return (activity, false, false) }
            if UserDefaults.standard.bool(forKey: DefaultsKey.notchReturnHome) {
                let saved = UserDefaults.standard.string(forKey: DefaultsKey.notchHomeModule) ?? ""
                switch NotchReopeningDestination(rawValue: saved) {
                case .appPanel: return (modules.contains(.controls) ? .controls : modules.first ?? .controls, true, false)
                case .explore: return (selected, false, true)
                case nil:
                    let home = NotchModule(rawValue: saved) ?? .controls
                    return (modules.contains(home) ? home : modules.first ?? .controls, false, false)
                }
            }
        }
        return (selected, false, false)
    }

    var reopeningModule: NotchModule {
        reopeningDestination.module
    }

    /// A compact strip opens its activity's page, as opening the island does:
    /// unless the user turned off opening the visible activity, in which case
    /// the reopening choice decides here too.
    func openActivity(_ module: NotchModule) {
        let opensActivity = UserDefaults.standard.object(forKey: DefaultsKey.notchOpensActivity) as? Bool ?? true
        if opensActivity { open(module) } else { open() }
    }

    /// Opens the Calendar page scrolled to the countdown's event.
    func openCountdownEvent() {
        let calendar = NotchCalendarService.shared
        calendar.revealing = calendar.countdown?.event.id
        openActivity(.calendar)
        // Explore or an app panel opened in the page's place keeps no event
        // for a later visit to Calendar.
        if !expanded || selected != .calendar || showingSections || showingAppPanel { calendar.revealing = nil }
    }

    /// Opens a Teams, Zoom or Google Meet link from the countdown event.
    func joinCountdownMeeting() {
        guard let url = NotchCalendarService.shared.countdown?.event.meetingURL else { return }
        NSWorkspace.shared.open(url)
    }

    /// A floating capsule's Join icon is under the pointer, and the countdown
    /// still has a meeting link to open.
    var calendarStripJoinsOnActivate: Bool {
        calendarJoinHovered && NotchCalendarSupport.showsJoinButton(for: NotchCalendarService.shared.countdown)
    }

    /// The capsule strip reports the pointer resting on its Join icon, or leaving it.
    func hoverCalendarJoin(entered: Bool) {
        if calendarJoinHovered != entered { calendarJoinHovered = entered }
    }

    /// Passing nil for focus navigates an already open island without changing
    /// keyboard ownership or whether a pointer exit dismisses it.
    func open(_ module: NotchModule? = nil, pinned: Bool = false, takeFocus: Bool? = true,
              appPanel: Bool = false, metric: MetricDetailKind? = nil, feedback: Bool = true, sections: Bool = false) {
        guard NotchSupport.isEnabled(), !suspended else { return }
        // The capture controls cover the open page and hold collapsing off, so
        // an island opened now would wait behind them and open by itself once
        // they end. Like a click on the closed island, opening expands them.
        if captureControls != nil { expandCaptureControls(); return }
        if !running || self.panel == nil { syncWithPreferences() }
        else { refreshModules() }
        guard let panel else { return }
        let reopening = reopeningDestination
        let useReopeningSurface = module == nil && !expanded && !appPanel && !sections && metric == nil
        let destination = module.flatMap { modules.contains($0) ? $0 : nil } ?? reopening.module
        let appPanel = appPanel || (useReopeningSurface && reopening.appPanel)
        let sections = sections || (useReopeningSurface && reopening.sections)
        if useReopeningSurface && reopening.appPanel {
            Task { @MainActor in MenuPanelFocus.shared.showNormalPanel() }
        }
        if useReopeningSurface && reopening.sections {
            sectionQuery = ""
            sectionRow = 0
            highlightedSection = destination
        }
        let metric = metric.flatMap { metricIsAvailable($0) ? $0 : nil }
        let closesCommandBar = showingCommandBar
        let changesPresentation = !expanded || selected != destination || closesCommandBar
            || showingAppPanel != appPanel || selectedMetric != metric || showingSections != sections
        if changesPresentation, destination == .tools, !appPanel, !sections, metric == nil {
            QuickLauncherService.shared.prepareForPresentation()
        }
        Task { @MainActor in (NSApp.delegate as? AppDelegate)?.closePopover(preservingNotch: true) }
        if !expanded, modules.contains(.clipboard) { ClipboardHistoryService.shared.rememberPasteTarget() }
        panel.acceptsKeyFocus = true
        hoverState.open()
        hoverWork?.cancel()
        // Entering a detail decides what lies behind it; switching details or
        // passing through the gallery keeps that answer.
        if !expanded {
            detailHasPage = false
            showsKeyboardFocus = false
        }
        else if appPanel || metric != nil, !showingAppPanel, selectedMetric == nil { detailHasPage = true }
        // Following the closed island ends the moment it opens, before a page
        // or a capture preview under the pointer can be told the pointer left.
        // An open page is followed again only from an exit report.
        if !expanded { removeHoverExitMonitors() }
        let mascotFrom = mascotBridgeStart(opening: true)
        // Read before the strip gives way to the page.
        let coverStart = coverFlightStart(destination: destination, appPanel: appPanel, sections: sections, metric: metric)
        mutatePresentation(transitionContent: !changesPresentation ? .none : !expanded ? .reveal
                               : pageSlide(to: destination, appPanel: appPanel, metric: metric, sections: sections)) {
            showingCommandBar = false
            showingAppPanel = appPanel
            showingSections = sections
            if selected != destination { selected = destination }
            if pinned { self.pinned = true }
            selectedMetric = metric
            peeking = false
            if let takeFocus { openedByHover = !takeFocus }
            expanded = true
            // The open island covers a mirrored banner, and the inbox keeps
            // the message; a held one must not reappear after collapsing.
            if notice?.notificationID != nil { noticeWork?.cancel(); noticeWork = nil; notice = nil; noticeExpanded = false }
        }
        if let mascotFrom { bridgeMascot(from: mascotFrom, opening: true) }
        if let coverStart { flyCover(from: coverStart) }
        inside = windowHost?.containsHover(NSEvent.mouseLocation) == true
        installEventMonitors()
        syncVisibleConsumers()
        if takeFocus == true { panel.makeKey() }
        if feedback, changesPresentation { provideHapticFeedback() }
        if closesCommandBar { commandBarDidClose() }
        // Choosing the camera page by a click, a key or the sections is the
        // request for the mirror; opening under the pointer, or swiping to the
        // page, still waits.
        if changesPresentation, takeFocus == true, destination == .camera, !appPanel, !sections, metric == nil {
            CameraPreviewService.shared.showEmbedded()
        }
    }

    func collapse() {
        guard captureControls == nil, !heldDrag else { return }
        mascotPocketCardShown = false
        endCoverFlight()
        // Closed on purpose, by Escape or the notch: a send that never
        // reported back must not keep the next opening from closing on a click.
        ShelfSharePresenter.forgetSending()
        let closeCapture = detachCaptureIfClosingOnCollapse()
        let closesCommandBar = showingCommandBar
        hoverState.close(pointerInside: windowHost?.containsHover(NSEvent.mouseLocation) == true)
        pinned = false
        clipboardPinnedOnly = false
        hoverWork?.cancel(); hoverWork = nil
        if noticeExpanded { noticeWork?.cancel(); noticeWork = nil }
        let mascotFrom = mascotBridgeStart(opening: false)
        // The keyboard goes first: AppKit lays the window out again as it stops
        // being the key one, which cut a closing motion that had just begun.
        panel?.acceptsKeyFocus = false
        resignPanelKey()
        mutatePresentation(transitionContent: expanded || peeking || noticeExpanded ? .dismiss : .none) {
            if noticeExpanded { notice = nil; noticeExpanded = false }
            expanded = false
            openedByHover = false
            peeking = false
            selectedMetric = nil
            showingAppPanel = false
            showingSections = false
            showingCommandBar = false
            sectionQuery = ""
            highlightedSection = nil
            sectionRow = 0
        }
        if let mascotFrom { bridgeMascot(from: mascotFrom, opening: false) }
        if closesCommandBar { commandBarDidClose() }
        removeEventMonitors()
        syncVisibleConsumers()
        closeCapture?()
    }

    func toggle() { expanded ? collapse() : open() }

    /// The island stays on screen, so only a manual resign takes its keyboard.
    /// While RyzenStatus stays the active app (its Settings window is open, for
    /// example), that clears just the panel's own flag: AppKit keeps the island
    /// as its key window, typing still lands there, and a later makeKey()
    /// changes nothing, so a reopened Scratchpad gets no caret. The keyboard
    /// goes back to the app's frontmost regular window on this Space, as
    /// closing a window does.
    func resignPanelKey() {
        guard let panel else { return }
        panel.resignKey()
        guard NSApp.keyWindow === panel,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier,
              let next = NSApp.orderedWindows.first(where: {
                  $0 !== panel && $0.isVisible && $0.isOnActiveSpace && $0.canBecomeMain
              })
        else { return }
        next.makeKey()
    }

    func setMusicDetailsVisible(_ visible: Bool) {
        guard visible != musicDetailVisible else { return }
        mutatePresentation { musicDetailVisible = visible }
    }

    /// A level reading below the page takes a row of its own, and the island
    /// grows by it while the reading shows.
    func setLevelRowVisible(_ visible: Bool) {
        guard visible != levelRowVisible else { return }
        mutatePresentation { levelRowVisible = visible }
    }

    /// The Pomodoro's readouts add a row to the timer's page, so choosing a
    /// mode can change the open island's height. The new mode fades in as a
    /// new page does while the island springs to its size. Left to the
    /// preference sync, the open island jumped there a moment later.
    func selectTimerMode(_ mode: NotchTimerMode) {
        guard mode != NotchTimerSupport.savedMode() else { return }
        UserDefaults.standard.set(mode.rawValue, forKey: DefaultsKey.notchTimerMode)
        refreshPresentation(transitionContent: .replace)
    }

    @discardableResult
    func showClipboard(toggle: Bool = false) -> Bool {
        guard acceptsUserInteraction, NotchSupport.routesClipboardWindow() else { return false }
        if toggle, expanded, selected == .clipboard, !showingAppPanel, !showingSections, !showingCommandBar { collapse() }
        else { open(.clipboard) }
        return true
    }

    func hover(_ entered: Bool, afterIslandDrag: Bool = false) {
        guard running, !suspended, !hiddenAtRestInFullscreen || watchesHiddenHover else { removeHoverExitMonitors(); return }
        let point = NSEvent.mouseLocation
        let wasInside = inside
        let showedPicker = showsCompactActivityPicker
        // Below the menu bar the strip under the bar counts as the island too,
        // whether nothing is drawn there or only the companion.
        let floatingStrip = (floatsWithNothingToShow || floatsWithCompanionOnly)
            && geometry.floatingHoverStrip?.contains(point) == true
            && windowHost?.isConcealedForMissionControl == false
        inside = watchesHiddenHover ? geometry.contains(point, in: geometry.collapsed)
            && windowHost?.isConcealedForMissionControl == false
            : floatingStrip || windowHost?.containsHover(point) == true || pointerOverChildWindow(point)
        hoverState.update(pointerInside: inside)
        // Coming onto the closed island names the song again.
        if inside, !wasInside, !expanded, !peeking, notice == nil { nameCapsuleSong(again: true) }
        // The music strip names its song only while the pointer stays on the
        // island: leaving ends it, and a name left from before goes on return.
        let unnamesMusic = inside != wasInside && endMusicStripHover(leaving: !inside)
        if inside != wasInside, !inside { calendarJoinHovered = false }
        // A full hover opening goes straight from its resting size to the page.
        // The activity picker replaces that opening and keeps its hover response.
        let opensOnHover = hoverOpeningEnabled
            && UserDefaults.standard.bool(forKey: DefaultsKey.notchHoverExpands) && !showsCompactActivityPicker
        let emphasize = inside && !hiddenInFullscreen && !hiddenUntilHover && !expanded && !peeking && !dragPlaceholder
            && notice == nil && captureControls == nil && !opensOnHover
            && UserDefaults.standard.bool(forKey: DefaultsKey.notchHoverGrows)
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        // An empty floating island comes on screen as the pointer reaches its strip.
        let revealsFloating = inside != wasInside && floatsWithNothingToShow
        if hoverEmphasized != emphasize || showedPicker != showsCompactActivityPicker || unnamesMusic || revealsFloating {
            hoverEmphasized = emphasize
            // A song held on the island goes as the pointer leaves.
            if unnamesMusic { syncMenuSpaceMonitoring() }
            refreshPresentation()
        }
        defer { syncHoverExitMonitoring(entered: entered, point: point) }
        // Out of sight, hidden until hover or kept out of full screen, the
        // island hears every move on screen. A timed capture still attached
        // to it hears only the pointer reaching the island's place or leaving
        // it: each move told as an entry would hold its dismissal off for as
        // long as the island stays out of sight.
        if !watchesHiddenHover { captureHover?(entered) }
        else if inside != wasInside { captureHover?(inside) }
        if captureControls != nil {
            updateCaptureControlsHover(wasInside: wasInside)
            return
        }
        guard !pinned, !heldDrag, !keepsWorkingSurface else {
            hoverWork?.cancel(); hoverWork = nil
            // A dialog or menu keeps the island, not a banner the pointer left.
            if !inside { releaseNotification() }
            // Nothing opens from here, but an item under the closed island
            // still takes its place from the pointer that reaches it.
            if inside, !heldDrag { updateStatusItemOverlap() }
            return
        }
        // Overlapping tracking areas can report the same presence repeatedly.
        // Keep the first deadline until the pointer actually crosses the boundary.
        if inside == wasInside, let hoverWork, !hoverWork.isCancelled { return }
        let leavingPendingBanner = wasInside && !inside && hoverWork?.isCancelled == false ? notice?.notificationID : nil
        hoverWork?.cancel(); hoverWork = nil
        // The visible choices replace automatic opening while several
        // activities compete. Clicking the strip still opens its full page.
        if showsCompactActivityPicker { return }
        // A menu bar manager can move a status item into the island's
        // footprint. Check while the pointer is on the island — a hover
        // opening or a click would otherwise take the item's event — and keep
        // checking while the island is aside for it, until the pointer leaves.
        if compactActivity == nil {
            if inside {
                startStatusItemOverlapMonitoring()
            } else if !statusItemOverlap {
                stopStatusItemOverlapMonitoring()
            }
        }
        if inside {
            if holdsNotification, let id = notice?.notificationID {
                // A hold that cannot take the banner, as under a suppressed
                // hover, leaves the dismissal already scheduled untouched.
                _ = holdNotification(id)
                return
            }
            guard !hoverState.suppressed, (notice == nil || hiddenUntilHover), !expanded, !peeking, !dragPlaceholder,
                  hoverOpeningEnabled else { return }
            if !hiddenInFullscreen, compactActivity != nil, compactActivityGeometry.compactActivityWingWidth > 0,
               !UserDefaults.standard.bool(forKey: DefaultsKey.notchHoverExpands) { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.hoverWork = nil
                // An opening that is no longer eligible keeps any following:
                // an emphasis or a picker may still show, and the next move
                // decides whether it is still needed.
                guard self.running, !self.suspended, self.inside, !self.hoverState.suppressed,
                      !self.expanded, !self.peeking, !self.pinned, !self.heldDrag, !self.keepsWorkingSurface,
                      !self.showsCompactActivityPicker,
                      self.captureControls == nil, (self.notice == nil || self.hiddenUntilHover), !self.dragPlaceholder,
                      self.hoverOpeningEnabled, !self.statusItemOverlap,
                      !self.restingMenuItemOwnsPoint(NSEvent.mouseLocation),
                      self.windowHost?.blocksHoverReveal() == false,
                      self.restingHoverContains(NSEvent.mouseLocation) else { return }
                // Following the closed island ends as it opens or peeks.
                self.removeHoverExitMonitors()
                if UserDefaults.standard.bool(forKey: DefaultsKey.notchHoverExpands) {
                    self.open(takeFocus: false, feedback: false)
                } else {
                    self.mutatePresentation(transitionContent: .reveal) { self.peeking = true }
                }
            }
            hoverWork = work
            let delay = NotchSupport.sanitizedHoverDelay(UserDefaults.standard.double(forKey: DefaultsKey.notchHoverDelay))
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        } else if holdsNotification
                    || NotchSupport.closesOnPointerExit(expanded: expanded, peeking: peeking, openedByHover: openedByHover,
                        closeAfterClick: (wasInside || afterIslandDrag) && closesAfterClick) {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.hoverWork = nil
                guard self.running, !self.suspended, !self.inside,
                      self.windowHost?.containsHover(NSEvent.mouseLocation) != true,
                      !self.pointerOverChildWindow(NSEvent.mouseLocation) else { return }
                self.releaseNotification(restarting: leavingPendingBanner)
                guard !self.pinned, !self.heldDrag, !self.keepsWorkingSurface, self.captureControls == nil,
                      !AssistiveKeyboard.ownsCocoaPoint(NSEvent.mouseLocation),
                      NotchSupport.closesOnPointerExit(expanded: self.expanded, peeking: self.peeking, openedByHover: self.openedByHover,
                                                       typing: self.typingHoldsIsland,
                                                       closeAfterClick: self.closesAfterClick) else { return }
                self.collapse()
            }
            hoverWork = work
            let delay = NotchSupport.closeDelay()
            DispatchQueue.main.asyncAfter(deadline: .now() + (expanded || noticeExpanded ? delay : 0.12), execute: work)
        }
    }

    /// AppKit reports hover from the mouse moves it receives, and those can
    /// stop while the pointer crosses the transparent margin around the
    /// floating controls. One can even carry another window's coordinates.
    /// An exit can then arrive with the pointer still in that margin and be
    /// the last report. From such an exit until AppKit reports the pointer
    /// again, every move is checked here, so leaving still closes the island.
    /// The closed island's hover emphasis has the same gap, and worse: a fast
    /// pass up through the top edge to a display above can report its exit
    /// while the pointer still touches the island, or no exit at all. So while
    /// the emphasis shows or hover waits for an opening or reentry after an
    /// explicit close, moves are followed. A pointer at rest costs nothing.
    private func syncHoverExitMonitoring(entered: Bool, point: CGPoint) {
        // A timed capture stays attached to the closed island until its timer
        // ends, and each followed move would tell it the pointer left, which
        // restarts its dismissal under a pointer that came back to reopen it.
        let followsClosedHover = inside && !expanded && !peeking && notice == nil
            && (hoverWork?.isCancelled == false
                || hoverState.suppressed && hoverOpeningEnabled)
        // The music strip's name, or a song paused from its button, lasts
        // until the pointer leaves, with or without an emphasis to follow.
        let keepsMusicStrip = musicStripNamed || musicStripHeldSong != nil
        let watching = ((hoverEmphasized || followsClosedHover || keepsMusicStrip) && captureHover == nil
                || !entered && NotchSupport.closesOnPointerExit(expanded: expanded, peeking: peeking, openedByHover: openedByHover,
                    closeAfterClick: closesAfterClick))
            && captureControls == nil && !pinned && !heldDrag && !hiddenUntilHover && !keepsWorkingSurface
            // Once watching, a pointer that leaves and slips back unreported is still seen.
            && (!hoverExitMonitors.isEmpty || windowHost?.containsHover(point) == true)
        guard watching else { removeHoverExitMonitors(); return }
        guard hoverExitMonitors.isEmpty else { return }
        let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        if let token = NSEvent.addGlobalMonitorForEvents(matching: moves, handler: { [weak self] _ in
            self?.hover(false)
        }) { hoverExitMonitors.append(token) }
        if let token = NSEvent.addLocalMonitorForEvents(matching: moves, handler: { [weak self] event in
            self?.hover(false)
            return event
        }) { hoverExitMonitors.append(token) }
    }

    private func removeHoverExitMonitors() {
        hoverExitMonitors.forEach(NSEvent.removeMonitor)
        hoverExitMonitors.removeAll()
    }

    /// A mirrored banner the pointer can hold: on screen and not covered.
    /// Hidden mode keeps its notices out of reach, as the surface is not shown.
    private var holdsNotification: Bool {
        notice?.notificationID != nil && noticeCanPresent && !hiddenUntilHover
    }

    private var canOpenNotificationOnHover: Bool {
        !hoverState.suppressed && !pinned && !heldDrag && !keepsWorkingSurface
            && UserDefaults.standard.bool(forKey: DefaultsKey.notchOpenOnHover)
            && windowHost?.containsHover(NSEvent.mouseLocation) == true
    }

    /// An open preview stays under the pointer. Until it actually opens, the
    /// banner keeps a dismissal even if its pending hover is cancelled.
    @discardableResult
    private func holdNotification(_ id: UUID) -> Bool {
        if noticeExpanded { return true }
        guard canOpenNotificationOnHover, let notice else { return false }
        // Entering just before expiry still leaves time for a deliberate hover.
        scheduleNoticeDismissal(after: notice.event.duration)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.hoverWork = nil
            guard self.running, !self.suspended, self.inside, self.holdsNotification,
                  self.notice?.notificationID == id, !self.noticeExpanded, self.canOpenNotificationOnHover else { return }
            self.noticeWork?.cancel(); self.noticeWork = nil
            let offset = abs(NSEvent.mouseLocation.x - self.geometry.screen.midX)
            // The camera stays centered. Leave the pointer inside the visible
            // body of the card where its shoulder (or rounded capsule) ends.
            let inset = NotchLayout.shoulder + (self.geometry.floats ? NotchLayout.maximumCapsuleRadius : 0)
            self.mutatePresentation(transitionContent: .reveal) {
                self.notice?.minimumPreviewWidth = ceil(2 * (offset + inset + 1))
                self.peeking = false
                self.noticeExpanded = true
            }
            self.provideHapticFeedback()
        }
        hoverWork = work
        let delay = NotchSupport.sanitizedHoverDelay(UserDefaults.standard.double(forKey: DefaultsKey.notchHoverDelay))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        return true
    }

    /// Leaving closes an opened preview; a banner that was only held gets its
    /// full time again, so a quick pass over it never cuts it short.
    private func releaseNotification(restarting pendingID: UUID? = nil) {
        guard let notice, let id = notice.notificationID, pendingID == nil || pendingID == id else { return }
        if noticeExpanded { dismissNotice() }
        else if noticeWork == nil || pendingID != nil { scheduleNoticeDismissal(after: notice.event.duration) }
    }

    private func syncNoticeWithPreferences() {
        guard let notice else { return }
        if !NotchSupport.routes(notice.event) || (notice.notificationID != nil && hiddenUntilHover) {
            dismissNotice()
        }
    }

    private func presentNotification(_ item: NotchSystemNotification) {
        let shown = show(NotchNotice(event: .systemNotification, title: item.content.title,
                                     detail: item.content.body, symbol: "bell.fill", notification: item.content, notificationID: item.id))
        if shown {
            if waitingNotification?.id == item.id { waitingNotification = nil }
            if !expanded, captureControls == nil, !dragPlaceholder {
                NotchNotificationService.shared.hideNative(item.id)
            }
        } else if showsSystemFeedback, notice != nil {
            waitingNotification = item
        }
    }

    /// Once the busier notice has left, the waiting message appears if the
    /// person has not closed it and it is still recent.
    private func presentWaitingNotification() {
        guard let waiting = waitingNotification else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.waitingNotification?.id == waiting.id else { return }
            self.waitingNotification = nil
            guard self.notice == nil,
                  NotchNotificationSupport.stillWaits(received: waiting.received, now: Date()),
                  NotchNotificationService.shared.items.contains(where: { $0.id == waiting.id }) else { return }
            self.presentNotification(waiting)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + NotchMotion.departureHidden, execute: work)
    }

    private func scheduleNoticeDismissal(after duration: TimeInterval) {
        noticeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.dismissNotice()
            self?.presentWaitingNotification()
        }
        noticeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    var filteredSections: [NotchModule] {
        NotchSupport.filteredModules(modules, query: sectionQuery) { module in
            let language = L10n.shared.language
            let music = module == .music ? FeatureStrings.notch(language).music : ""
            return [module.title(language), module.rawValue, music].joined(separator: " ")
        }
    }

    func searchSections(_ query: String) {
        guard sectionQuery != query else { return }
        mutatePresentation {
            sectionQuery = query
            highlightedSection = filteredSections.first
        }
    }

    func toggleSections() {
        guard captureControls == nil, !heldDrag else { return }
        if showingSections {
            open(appPanel: showingAppPanel, metric: selectedMetric)
        } else {
            sectionQuery = ""
            // The gallery opens from its top, stepping only as far as the
            // current section's row.
            sectionRow = 0
            highlightedSection = selected
            open(appPanel: showingAppPanel, metric: selectedMetric, sections: true)
        }
    }

    private var sectionRowLimits: (rows: Int, visible: Int) {
        let count = filteredSections.count
        return (NotchSectionPaging.rows(count: count, columns: geometry.sectionColumns), geometry.sectionRows(count: count))
    }

    /// Keyboard moves and search results keep the highlighted tile's row in
    /// view, moving the gallery no further than that row needs.
    private func revealHighlightedSection() {
        guard let target = highlightedSection, let index = filteredSections.firstIndex(of: target) else { return }
        let limits = sectionRowLimits
        let row = NotchSectionPaging.revealing(row: index / max(1, geometry.sectionColumns), first: sectionRow,
                                               rows: limits.rows, visible: limits.visible)
        if row != sectionRow { sectionRow = row }
    }

    /// Rest the gallery on `row`, within the rows it has.
    func showSectionRow(_ row: Int) {
        let limits = sectionRowLimits
        let next = NotchSectionPaging.clamped(row, rows: limits.rows, visible: limits.visible)
        guard next != sectionRow else { return }
        sectionRow = next
        provideHapticFeedback()
    }

    func scrollSections(by rows: Int) { showSectionRow(sectionRow + rows) }

    private func handleSectionKey(_ event: NSEvent) -> Bool {
        guard showingSections,
              (panel?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if event.keyCode == 48, modifiers.isEmpty || modifiers == .shift {
            highlightedSection = NotchSupport.adjacentModule(to: highlightedSection, modules: filteredSections,
                                                             backwards: modifiers == .shift)
            return true
        }
        guard modifiers.isEmpty else { return false }
        if event.keyCode == 36 || event.keyCode == 76 {
            if let target = highlightedSection, filteredSections.contains(target) { select(target) }
            return true
        }
        let direction: QuickToolsSupport.GridDirection
        switch event.keyCode {
        case 123 where sectionQuery.isEmpty: direction = .left
        case 124 where sectionQuery.isEmpty: direction = .right
        case 125: direction = .down
        case 126: direction = .up
        default: return false
        }
        let sections = filteredSections
        guard !sections.isEmpty else { return true }
        // While typing, the side arrows keep editing the query and the
        // vertical pair steps through the matches in order.
        guard sectionQuery.isEmpty else {
            highlightedSection = NotchSupport.adjacentModule(to: highlightedSection, modules: sections,
                                                             backwards: direction == .up)
            return true
        }
        let index = highlightedSection.flatMap { sections.firstIndex(of: $0) } ?? 0
        highlightedSection = sections[QuickToolsSupport.gridIndex(after: index, count: sections.count,
                                                                   flow: .rows(columns: geometry.sectionColumns),
                                                                   direction: direction)]
        return true
    }

    /// The floating pad's tab shortcuts work on its page too. With one pad
    /// left, Command-W closes the island the way it hides the pad.
    private func handleScratchpadKey(_ event: NSEvent) -> Bool {
        guard selected == .scratchpad, !showingAppPanel, !showingSections, selectedMetric == nil else { return false }
        let pad = ScratchpadService.shared
        let commandOnly = event.modifierFlags.intersection([.command, .control, .option]) == .command
        let shift = event.modifierFlags.contains(.shift)
        guard let action = ScratchpadFocusedShortcut.action(charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                                                               commandOnly: commandOnly,
                                                               shift: shift,
                                                               canCreatePad: pad.canCreatePad,
                                                               canClosePad: pad.canClosePad) else {
            // At the tab limit Command-T still belongs to the pad, not the text.
            return commandOnly && !shift && event.charactersIgnoringModifiers?.lowercased() == "t"
        }
        switch action {
        case .createPad: pad.createPad(defaultName: FeatureStrings.scratchpad(L10n.shared.language).pageTitle)
        case .closeSelectedPad: scratchpadCloseSerial += 1
        case .hidePad: collapse()
        case .find: requestScratchpadFind(.showFindInterface)
        case .findNext: requestScratchpadFind(.nextMatch)
        case .findPrevious: requestScratchpadFind(.previousMatch)
        }
        return true
    }

    /// The editor lives in the view, so the request goes out as a serial and
    /// the view reads which of the finder's actions it was for.
    private func requestScratchpadFind(_ action: NSTextFinder.Action) {
        scratchpadFindAction = action
        scratchpadFindSerial += 1
    }

    private func handleClipboardPasteKey(_ event: NSEvent) -> Bool {
        guard selected == .clipboard, !showingAppPanel, !showingSections, selectedMetric == nil else { return false }
        let commandOnly = event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command
        guard let index = NotchClipboardPastePress.index(keyCode: event.keyCode, commandOnly: commandOnly)
        else { return false }
        clipboardPastePress = NotchClipboardPastePress(serial: (clipboardPastePress?.serial ?? 0) &+ 1, index: index)
        return true
    }

    func activateQuickAction(_ action: NotchQuickAction) {
        guard NotchSupport.isEnabled(), action.isAvailable() else { return }
        switch action {
        case .explore: toggleSections()
        case .settings: openSettings()
        case .pin: pinned.toggle()
        case .module(let module): select(module)
        case .control(let item):
            switch item {
            case .keepAwake: KeepAwakeManager.shared.toggle()
            case .microphone: MicMuteService.shared.toggle()
            case .screenshot: perform { ScreenshotService.shared.capture() }
            case .recording: perform { ScreenRecorderService.shared.toggle() }
            case .speedTest: showMetric(.network)
            case .panel: openAppPanel()
            case .mixer: select(.mixer)
            case .music: select(.music)
            case .timer: select(.timer)
            case .calendar: select(.calendar)
            case .commandBar: perform { CommandBarService.shared.show() }
            case .scratchpad: openScratchpad()
            case .volume, .brightness, .keyboardLight: select(.controls)
            }
        }
    }

    func select(_ module: NotchModule) {
        guard modules.contains(module) else { return }
        open(module)
    }

    /// The pad lives in the island when its page is on; otherwise the
    /// shortcut opens the floating pad as it always did.
    func openScratchpad() {
        if !showScratchpad() { perform { ScratchpadService.shared.show() } }
    }

    @discardableResult
    func showScratchpad(toggle: Bool = false) -> Bool {
        guard NotchSupport.routesScratchpad(), acceptsUserInteraction else { return false }
        // Without a regular window to take the keyboard back, resignPanelKey()
        // leaves AppKit keeping the island as its key window while the panel's
        // own flag is clear. AppKit's record still means the island has the keyboard.
        if toggle, expanded, selected == .scratchpad, !showingAppPanel, !showingSections, !showingCommandBar,
           selectedMetric == nil, let panel, panel.isKeyWindow || NSApp.keyWindow === panel { collapse() }
        else { open(.scratchpad) }
        return true
    }

    func openAppPanel(toggle: Bool = false) {
        if toggle, expanded, showingAppPanel, !showingSections, !showingCommandBar { collapse(); return }
        Task { @MainActor in MenuPanelFocus.shared.showNormalPanel() }
        open(.controls, appPanel: true)
        // The toggling route is the menu bar's. Opened from there, the panel
        // has nothing behind it and closes on Escape, like the menu panel.
        if toggle { detailHasPage = false }
    }

    func openQuickPanel(toggle: Bool = false) -> Bool {
        guard NotchSupport.routesQuickPanel(), acceptsUserInteraction else { return false }
        if toggle, expanded, selected == .tools, !showingSections, !showingCommandBar { collapse() }
        else { open(.tools) }
        return true
    }

    func openShelf(toggle: Bool = false) -> Bool {
        guard NotchSupport.routesShelf(), acceptsUserInteraction else { return false }
        if toggle, expanded, selected == .files, !showingSections, !showingCommandBar { collapse() }
        else { open(.files) }
        return true
    }

    func showMetric(_ metric: MetricDetailKind, toggle: Bool = false) {
        guard metricIsAvailable(metric) else { return }
        if toggle, expanded, selectedMetric == metric, !showingSections, !showingCommandBar { collapse(); return }
        open(.system, metric: metric)
        // A metric opened from its menu bar item closes on Escape, like the popover.
        if toggle { detailHasPage = false }
    }

    /// Fan Control is a single card, so its detail fits the card instead of
    /// opening a tall, mostly empty page. A taller card still scrolls in it.
    func updateFanDetailHeight(_ height: CGFloat) {}

    func goBack() {
        let changesPresentation = selectedMetric != nil || showingAppPanel
        mutatePresentation(transitionContent: changesPresentation ? .replace : .none) { selectedMetric = nil; showingAppPanel = false }
        syncVisibleConsumers()
        if changesPresentation { provideHapticFeedback() }
    }

    /// Escape steps back one level: a detail returns to its page as the Back
    /// button does, a page closes the layer it shows, and the island closes
    /// once nothing lies behind.
    private func stepBack() {
        guard captureControls == nil, !heldDrag else { return }
        if showingAppPanel || selectedMetric != nil {
            if detailHasPage { goBack() } else { collapse() }
        } else if let close = pageLayers[selected] {
            close()
        } else {
            collapse()
        }
    }

    /// A page reports the layer it shows over its content with how to close
    /// it, and nil once the layer or the page is gone.
    func setPageLayer(_ module: NotchModule, close: (() -> Void)?) {
        pageLayers[module] = close
    }

    func provideHapticFeedback() {
        guard acceptsUserInteraction, panel?.isVisible == true, NotchSupport.usesHapticFeedback() else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .default)
    }

    func fileDragChanged(_ active: Bool, internalDrag: Bool = false) {
        guard running, !suspended, internalDrag || NotchSupport.routesShelf() else { return }
        // A drag that began in the island counts as a visit even when AppKit
        // last reported an exit while the drag still held the page open.
        let finishedIslandDrag = heldDrag && internalDrag && !active
        heldDrag = active && internalDrag
        if !heldDrag { shelfDragExitWork?.cancel(); shelfDragExitWork = nil }
        if active, !internalDrag, NotchSupport.revealsShelfDrag(), !expanded {
            if NotchSupport.dragHintChanges(shown: dragPlaceholder, peeking: peeking, active: true) {
                mutatePresentation { dragPlaceholder = true; peeking = false }
            }
        } else if !active {
            if NotchSupport.dragHintChanges(shown: dragPlaceholder, peeking: peeking, active: false) {
                mutatePresentation { dragPlaceholder = false }
            }
            inside = windowHost?.containsHover(NSEvent.mouseLocation) == true
            if !inside, !pinned { hover(false, afterIslandDrag: finishedIslandDrag) }
        }
        // The companion in the drop hint watches the file come.
        if active, dragPlaceholder, NotchMascotSupport.isEnabled() {
            NotificationCenter.default.post(name: .notchMascotDragMoved, object: nil)
        }
    }

    /// A tile dragged out of the island's shelf is usually headed for
    /// something the open island covers, such as a browser's tabs. Once it
    /// stays out for the close delay, the island closes for the rest of the
    /// drag, unless it is pinned; coming back in first keeps it open.
    func shelfDragMoved(to point: CGPoint) {
        // AppKit reports every move of the drag, so the cheap checks go first.
        guard heldDrag, expanded, !pinned, windowHost?.containsHover(point) != true,
              !pointerOverChildWindow(point), !keepsWorkingSurface else {
            shelfDragExitWork?.cancel(); shelfDragExitWork = nil
            return
        }
        guard shelfDragExitWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.shelfDragExitWork = nil
            guard self.heldDrag, self.expanded, !self.pinned, !self.keepsWorkingSurface,
                  self.windowHost?.containsHover(NSEvent.mouseLocation) != true,
                  !self.pointerOverChildWindow(NSEvent.mouseLocation) else { return }
            // The drag goes on, and ends, without an island to hold open.
            self.heldDrag = false
            self.collapse()
        }
        shelfDragExitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NotchSupport.closeDelay(), execute: work)
    }

    func presentCaptureControls(_ options: ScreenCaptureSelectionOptions, cancel: @escaping () -> Void) {
        guard acceptsSystemFeedback else { cancel(); return }
        let closeCapture = detachCaptureIfClosingOnCollapse()
        pinned = false
        captureControlsCancel = cancel
        captureControls = options
        // The controls wait compact around the camera, clear of what is being
        // captured, and open while the pointer rests on them.
        captureControlsCollapsed = true
        captureSelectionInProgress = false
        options.onSelectionProgressChange = { [weak self, weak options] active in
            guard let self, let options, self.captureControls === options else { return }
            self.setCaptureSelectionInProgress(active)
        }
        captureControlsSubscription = options.$selectedTool.dropFirst()
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.objectWillChange.send()
                self?.refreshPresentation()
                self?.updateCaptureControlsClickThrough()
                self?.scheduleCaptureControlsCollapse()
            }
        // A Command Bar open in the island closes with it, or it would keep
        // the island's keys while the controls are up.
        let closesCommandBar = showingCommandBar
        showingCommandBar = false
        expanded = false
        showingSections = false
        peeking = false
        notice = nil
        noticeExpanded = false
        hoverWork?.cancel()
        if closesCommandBar { commandBarDidClose() }
        removeEventMonitors()
        panel?.acceptsKeyFocus = true
        panel?.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()) + 1)
        refreshPresentation()
        // A pointer already resting there has not hovered them; it leaves and
        // comes back before they open.
        hoverState.close(pointerInside: windowHost?.containsHover(NSEvent.mouseLocation) == true)
        panel?.orderFrontRegardless()
        panel?.makeKey()
        installCaptureControlsClickThrough()
        syncVisibleConsumers()
        closeCapture?()
    }

    func collapseCaptureControls() {
        guard captureControls != nil else { return }
        captureControlsWork?.cancel(); captureControlsWork = nil
        hoverWork?.cancel(); hoverWork = nil
        hoverState.close(pointerInside: windowHost?.containsHover(NSEvent.mouseLocation) == true)
        captureControls?.hasFocusedControl = false
        captureControlsCollapsed = true
        refreshPresentation(animated: !captureSelectionInProgress)
        updateCaptureControlsClickThrough()
    }

    func expandCaptureControls() {
        guard captureControls != nil, !captureSelectionInProgress else { return }
        hoverWork?.cancel(); hoverWork = nil
        hoverState.open()
        captureControlsCollapsed = false
        refreshPresentation()
        panel?.makeKey()
        updateCaptureControlsClickThrough()
    }

    private func setCaptureSelectionInProgress(_ active: Bool) {
        guard captureControls != nil else { return }
        captureSelectionInProgress = active
        if active { collapseCaptureControls() }
        else {
            refreshPresentation()
            updateCaptureControlsClickThrough()
        }
    }

    /// Open controls close soon after the pointer leaves them. Opened with the
    /// pointer elsewhere, from the keyboard, they wait long enough for a
    /// control to take focus, which then keeps them open.
    func scheduleCaptureControlsCollapse(after delay: TimeInterval = 3) {
        captureControlsWork?.cancel(); captureControlsWork = nil
        guard let options = captureControls, !captureControlsCollapsed, !captureSelectionInProgress,
              !options.hasFocusedControl, !inside else { return }
        let work = DispatchWorkItem { [weak self, weak options] in
            guard let self, let options, self.captureControls === options else { return }
            self.captureControlsWork = nil
            guard !self.captureControlsCollapsed, !self.captureSelectionInProgress,
                  !options.hasFocusedControl, !self.trackingMenu,
                  self.panel?.attachedSheet == nil,
                  self.windowHost?.containsHover(NSEvent.mouseLocation) != true else { return }
            self.collapseCaptureControls()
        }
        captureControlsWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func updateCaptureControlsHover(wasInside: Bool) {
        guard let options = captureControls, !captureSelectionInProgress else { return }
        if !captureControlsCollapsed {
            if inside {
                captureControlsWork?.cancel(); captureControlsWork = nil
            } else if wasInside {
                // Leaving closes them, as it closes an island opened by hover.
                scheduleCaptureControlsCollapse(after: NotchQuickAccessLayout.hoverExitDelay)
            } else if captureControlsWork == nil {
                scheduleCaptureControlsCollapse()
            }
            return
        }
        if inside == wasInside, let hoverWork, !hoverWork.isCancelled { return }
        hoverWork?.cancel(); hoverWork = nil
        guard inside, !hoverState.suppressed else { return }
        let work = DispatchWorkItem { [weak self, weak options] in
            guard let self, let options, self.captureControls === options else { return }
            self.hoverWork = nil
            guard self.captureControlsCollapsed, !self.captureSelectionInProgress,
                  !self.hoverState.suppressed,
                  self.windowHost?.containsHover(NSEvent.mouseLocation) == true else { return }
            self.expandCaptureControls()
        }
        hoverWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    /// The capture-controls window covers the top center of the screen, over
    /// the selection surface. Only its visible controls should catch the
    /// mouse; everywhere else the click falls through to the selection beneath,
    /// so a region under the notch can still be dragged or a window clicked.
    private func updateCaptureControlsClickThrough() {
        guard let panel, captureControls != nil else { return }
        let point = NSEvent.mouseLocation
        // A collapsing animation still reserves the old window frame. Only
        // the compact target should own clicks while that space is released.
        let overControls = !captureSelectionInProgress && windowHost?.contains(point) == true
            && (!captureControlsCollapsed || windowHost?.containsHover(point) == true)
        windowHost?.setMouseEventsIgnored(!overControls)
        // While the panel catches the mouse it is the window under the pointer
        // across its whole frame, transparent parts included, so it must be the
        // one reporting the move that leaves the controls; otherwise the next
        // click there would be swallowed. Away from the controls the selection
        // surface reports every move itself, and the panel stays quiet.
        if panel.acceptsMouseMovedEvents != overControls { panel.acceptsMouseMovedEvents = overControls }
        hover(overControls)
    }

    private func installCaptureControlsClickThrough() {
        guard captureControlsMonitors.isEmpty else { return }
        // The selection surface below is this app's own window and already
        // tracks the pointer, so a local monitor sees every move that could
        // reach a control. A global monitor would add a second, system-wide
        // stream of every move at the mouse's full rate, and asking the key
        // panel for moved events on top of that starved the selector: with
        // both installed it received fewer events and trailed the pointer.
        let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged,
                                            .rightMouseDragged, .otherMouseDragged]
        if let token = NSEvent.addLocalMonitorForEvents(matching: moves, handler: { [weak self] event in
            self?.updateCaptureControlsClickThrough(); return event
        }) { captureControlsMonitors.append(token) }
        updateCaptureControlsClickThrough()
    }

    private func removeCaptureControlsClickThrough() {
        captureControlsMonitors.forEach(NSEvent.removeMonitor)
        captureControlsMonitors.removeAll()
        windowHost?.setMouseEventsIgnored(false)
        panel?.acceptsMouseMovedEvents = false
    }

    private func missionControlDidRestore() {
        if captureControls != nil { updateCaptureControlsClickThrough() }
        else { hover(windowHost?.containsHover(NSEvent.mouseLocation) == true) }
        // A pointer that crossed displays during Mission Control is followed now.
        schedulePointerFollow()
    }

    func endCaptureControls() {
        guard captureControls != nil else { return }
        captureControlsWork?.cancel(); captureControlsWork = nil
        hoverWork?.cancel(); hoverWork = nil
        captureControls?.onSelectionProgressChange = nil
        geometry.compactSideRoom = nil
        captureControls = nil
        captureControlsCollapsed = false
        captureSelectionInProgress = false
        captureControlsSubscription = nil
        captureControlsCancel = nil
        removeCaptureControlsClickThrough()
        panel?.level = NotchPanel.normalLevel
        panel?.acceptsKeyFocus = false
        resignPanelKey()
        refreshPresentation()
        syncVisibleConsumers()
    }

    func cancelCaptureControls() { captureControlsCancel?() }

    func openSettings() {
        openSettings(showing: nil)
    }

    /// Opens the companion's own settings.
    /// `shop` opens it on the accessories, where the shop is.
    func openCompanionSettings(shop: Bool = false) {
        collapse()
        Task { @MainActor in
            SettingsRouter.shared.request(FeatureSettingsDestination(.notch))
            // After the request, which drops any companion hint nobody took.
            SettingsRouter.shared.notchCompanion = true
            if shop { SettingsRouter.shared.notchCompanionShop = true }
            (NSApp.delegate as? AppDelegate)?.openSettingsWindow()
        }
    }

    /// Opens the Dynamic Island settings, on one section's options when given.
    func openSettings(showing module: NotchModule?) {
        collapse()
        let destination = module.map { FeatureSettingsDestination(notch: .module($0)) }
            ?? FeatureSettingsDestination(.notch)
        Task { @MainActor in
            SettingsRouter.shared.request(destination)
            (NSApp.delegate as? AppDelegate)?.openSettingsWindow()
        }
    }

    func perform(_ action: @escaping () -> Void) {
        collapse()
        if let windowHost { windowHost.whenSettled(action) }
        else { DispatchQueue.main.async(execute: action) }
    }

    func canAcceptFileDrop(_ pasteboard: NSPasteboard) -> Bool {
        // Leave file drags to the open media card as they cross the island's
        // edge. The Files page keeps its own Shelf / Optimize destination.
        acceptsUserInteraction && captureControls == nil && modules.contains(.files)
            && !(directMediaDropWorkspace != nil && pasteboard.types?.contains(.fileURL) == true)
            && AppFeature.shelf.isAvailable
            && UserDefaults.standard.bool(forKey: DefaultsKey.shelfEnabled)
    }

    func beginFileDrop(_ pasteboard: NSPasteboard) {
        guard canAcceptFileDrop(pasteboard) else { return }
        choosingFileDropDestination = NotchFileToolsService.shared.mediaDropContent(for: pasteboard) != nil
        targetsMediaDrop = false
        open(.files, takeFocus: false)
    }

    @discardableResult
    func updateFileDrop(at point: CGPoint) -> Bool {
        let targeted = choosingFileDropDestination
            && NotchFileToolsSupport.mediaDropArea(in: expandedGeometry, size: surfaceSize).contains(point)
        if targetsMediaDrop != targeted { targetsMediaDrop = targeted }
        return !targeted || NotchFileToolsService.shared.canAcceptMediaDrop
    }

    func endFileDrop() {
        let changed = choosingFileDropDestination
        if changed { choosingFileDropDestination = false }
        if targetsMediaDrop { targetsMediaDrop = false }
        if changed, acceptsUserInteraction { refreshPresentation() }
    }

    func keepFileInteractionOpen(_ active: Bool) {
        fileInteractionActive = active
        hover(false)
    }

    func accept(_ pasteboard: NSPasteboard) -> Bool {
        defer { endFileDrop() }
        guard canAcceptFileDrop(pasteboard) else { return false }
        let optimize = choosingFileDropDestination && targetsMediaDrop
        let accepted = optimize
            ? NotchFileToolsService.shared.openMediaDrop(pasteboard)
            : ShelfService.shared.acceptDrop(pasteboard: pasteboard)
        if accepted {
            heldDrag = false
            dragPlaceholder = false
            if !optimize { NotchFileToolsService.shared.hideMedia() }
            open(.files)
            // A little hop for the file it watched come in, once the island rests again.
            reactMascot(.celebrate, patience: 30)
        }
        return accepted
    }

    @discardableResult
    func show(_ incoming: NotchNotice) -> Bool {
        moveForNotice(incoming.event)
        guard showsSystemFeedback, NotchSupport.routes(incoming.event),
              NotchSupport.shouldReplace(notice?.event, with: incoming.event, held: noticeExpanded) else { return false }
        // A replacement can see the pointer outside before the old banner's
        // tracking exit. Its pending opening must not restart the new timer.
        if inside, holdsNotification, !noticeExpanded {
            hoverWork?.cancel(); hoverWork = nil
        }
        noticeWork?.cancel(); noticeWork = nil
        var incoming = incoming
        if incoming.notification != nil, let shown = notice, shown.notification != nil, noticeCanPresent, !noticeExpanded {
            incoming.minimumWings = shown.wings(in: geometry)
        }
        let keepsPreview = noticeExpanded && incoming.notificationID != nil
            && windowHost?.containsHover(NSEvent.mouseLocation) == true
        if keepsPreview, let shown = notice { incoming.minimumPreviewWidth = shown.minimumPreviewWidth }
        // Slider and key bursts only replace the displayed value. They never
        // restart a window resize or enqueue another layout animation.
        let transition: NotchContentTransition = !noticeCanPresent ? .none
            : notice == nil ? .reveal : notice?.event != incoming.event || noticeExpanded ? .replace : .none
        let mascotFrom = mascotNoticeBridgeStart(for: incoming)
        // The same notice with a new reading only fits its width, steadily.
        noticeFitsInPlace = noticeCanPresent && !noticeExpanded && !keepsPreview && notice?.event == incoming.event
        mutatePresentation(transitionContent: transition) {
            notice = incoming
            noticeExpanded = keepsPreview
        }
        if let mascotFrom { bridgeMascotIntoNotice(incoming, from: mascotFrom) }
        // A banner arriving under the pointer is held at once, whether the
        // pointer was already inside or an opening was pending. A hold that
        // cannot take it, as with "Open on hover" off or a suppressed hover,
        // leaves it its timer.
        if let id = incoming.notificationID, holdsNotification, windowHost?.containsHover(NSEvent.mouseLocation) == true {
            hoverWork?.cancel(); hoverWork = nil
            inside = true
            if !holdNotification(id) { scheduleNoticeDismissal(after: incoming.event.duration) }
        } else {
            scheduleNoticeDismissal(after: incoming.event.duration)
        }
        return true
    }

    /// With the island on every display, a full-screen app on the island's
    /// display would otherwise drop every notice while the other displays
    /// show an idle copy. The island moves to a display whose copy is showing,
    /// as a click on that copy brings it, and the notice appears there. It
    /// stays while the notice does, then follows the pointer back on its next move.
    private func moveForNotice(_ event: NotchEvent) {
        guard showsOnAllDisplays, acceptsUserInteraction, canFollowPointer, NotchSupport.routes(event) else { return }
        let screens = NSScreen.screens
        let visibleCopies = Set(mirrors.compactMap { $0.value.model.shown ? $0.key : nil })
        guard let target = NotchSupport.noticeDisplay(for: event, islandDisplay: displayID,
                                                      hiddenInFullscreen: hiddenInFullscreen,
                                                      displays: screens.map(\.notchDisplayID),
                                                      visibleCopies: visibleCopies),
              let screen = screens.first(where: { $0.notchDisplayID == target }) else { return }
        move(to: screen)
    }

    /// The strip keeps its outgoing button until another notice or page takes its place.
    var stripNotice: NotchNotice? {
        notice ?? (expanded || peeking ? nil : departingNotice)
    }

    func activateNotice(_ selectedNotice: NotchNotice, fromEdgePress: Bool = false) {
        guard acceptsSystemFeedback, noticeCanPresent, NotchSupport.routes(selectedNotice.event) else { return }
        let shown = stripNotice
        guard shown?.clickTarget == selectedNotice.clickTarget
            || (fromEdgePress && shown == nil) else { return }
        if let id = selectedNotice.notificationID {
            guard NotchNotificationService.shared.openingID == nil else { return }
            // The pointer stays where the banner was; like a click on the
            // island itself, this must not turn into a hover opening.
            settleNotificationHover()
            NotchNotificationService.shared.open(id) { [weak self] result in
                guard let self, self.acceptsSystemFeedback, self.noticeCanPresent, NotchSupport.routes(selectedNotice.event),
                      self.stripNotice == nil || self.stripNotice?.notificationID == id else { return }
                if self.notice?.notificationID == id { self.dismissNotice() }
                if result == .unavailable || result == .uncertain { self.open(.notifications) }
            }
            return
        }
        open(selectedNotice.event == .download ? .downloads : selectedNotice.event == .timer ? .timer
             : selectedNotice.event == .accessory ? .system : selectedNotice.event == .systemNotification ? .notifications
             : selectedNotice.event == .clipboard ? .clipboard : selectedNotice.event == .agents ? .agents
             : selectedNotice.event == .track ? .music : selectedNotice.event == .microphone ? .mixer
             : selectedNotice.event == .watch ? .watch : selectedNotice.event == .leave ? .calendar : .controls)
        // The notice grows into the page it led to, and stays gone after it closes.
        if expanded, (notice ?? departingNotice)?.clickTarget == selectedNotice.clickTarget { dismissNotice() }
    }

    /// Skipping through songs, or a title that lands before its artist, shows
    /// one notice for where playback settles. Until then the compact strip
    /// keeps the song it showed.
    private func scheduleTrackNotice() {
        trackWork?.cancel()
        if heldMusic == nil, let presentedMusic { heldMusic = presentedMusic }
        // With no song on the strip, as after a long gap between songs, the
        // new one waits too, so the notice is still where it first appears.
        if heldMusic == nil { awaitsTrackNotice = true }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.trackWork = nil
            // Released once the notice covers the strip, or when none can.
            defer { self.releaseTrackHold() }
            // The open island already shows the song, or holds something else
            // the person is doing.
            guard !self.expanded, !self.peeking, !self.dragPlaceholder, self.captureControls == nil,
                  let playback = NowPlayingService.shared.playback, playback.isPlaying,
                  let title = playback.track.title, !title.isEmpty else { return }
            self.show(NotchNotice(event: .track, title: title, detail: playback.track.artist ?? "",
                                  symbol: "music.note"))
        }
        trackWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// The reading that ends the song names nothing, another player's song or
    /// the next one paused. Held, the strip leaves as the song it showed, and
    /// its hiding ends the hold.
    private func holdEndingTrack() {
        if heldMusic == nil, let presentedMusic { heldMusic = presentedMusic }
    }

    /// The closed island turns to the live song. A song that waited for its
    /// notice appears now, unless a notice covers it, and the menu room is
    /// read again for the strip it brings.
    private func releaseTrackHold() {
        if heldMusic != nil {
            heldMusic = nil
            // A strip naming the song it held names the live one.
            fitNamedMusicStrip()
        }
        guard awaitsTrackNotice else { return }
        awaitsTrackNotice = false
        syncMenuSpaceMonitoring()
        if notice == nil { refreshPresentation() }
    }

    func showBrightness(_ level: Double) -> Bool {
        let text = FeatureStrings.notch(L10n.shared.language)
        return show(NotchNotice(event: .brightness, title: text.brightness,
                                detail: "\(BrightnessSupport.wholePercent(level))%",
                                symbol: "sun.max.fill", level: level))
    }

    @discardableResult
    func showKeyboardLight(_ level: Double) -> Bool {
        guard level.isFinite, (0...1).contains(level) else { return false }
        return show(NotchNotice(event: .keyboardLight,
                                title: FeatureStrings.brightness(L10n.shared.language).keyboardLight,
                                detail: "\(BrightnessSupport.wholePercent(level))%",
                                symbol: "keyboard", level: level))
    }

    /// The microphone switch reports here the way the volume does: its mark
    /// on one side of the camera, what happened on the other. False leaves
    /// the confirmation to its own panel.
    @discardableResult
    func showMicrophone(muted: Bool) -> Bool {
        // Only the closed island draws this notice. While it is open or busy
        // the floating confirmation keeps the job.
        guard noticeCanPresent else { return false }
        let text = L10n.shared.s
        return show(NotchNotice(event: .microphone, title: "",
                                detail: muted ? text.micMutedHUD : text.micUnmutedHUD,
                                symbol: muted ? "mic.slash.fill" : "mic.fill", mascot: muted ? .hush : .perk))
    }

    /// A partial result is confirmed by the floating panel alone, so the
    /// notice left by the press before it must not contradict the warning.
    func retractMicrophoneNotice() {
        guard notice?.event == .microphone else { return }
        dismissNotice()
    }

    /// The close button of a held preview also takes the message out of the
    /// inbox, like the close button of the inbox row.
    func dismissNotification(_ selectedNotice: NotchNotice) {
        guard notice == selectedNotice, let id = selectedNotice.notificationID else { return }
        settleNotificationHover()
        NotchNotificationService.shared.dismiss(id)
        dismissNotice()
    }

    private func settleNotificationHover() {
        hoverWork?.cancel(); hoverWork = nil
        hoverState.close(pointerInside: windowHost?.containsHover(NSEvent.mouseLocation) == true)
    }

    private func dismissNotice() {
        noticeWork?.cancel(); noticeWork = nil
        endDeparture()
        let transition: NotchContentTransition = notice == nil || !noticeCanPresent ? .none
            : noticeExpanded ? .dismiss : .depart
        let departing = transition == .depart ? notice : nil
        let mascotBack = mascotNoticeBridgeBackStart(from: departing)
        mutatePresentation(transitionContent: transition) {
            departingNotice = departing
            notice = nil
            noticeExpanded = false
        }
        if let mascotBack { bridgeMascotHome(from: mascotBack) }
        guard departingNotice != nil else { return }
        // Without motion the host hides the content at once; so does the view.
        guard windowHost?.departsContent == true else { endDeparture(restoringClicks: true); return }
        let work = DispatchWorkItem { [weak self] in self?.endDeparture(restoringClicks: true) }
        departureWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NotchMotion.departureHidden, execute: work)
    }

    private func endDeparture(restoringClicks: Bool = false) {
        departureWork?.cancel(); departureWork = nil
        guard departingNotice != nil else { return }
        departingNotice = nil
        windowHost?.finishDeparture()
        if restoringClicks { refreshPresentation() }
    }

    private var noticeCanPresent: Bool {
        !expanded && !dragPlaceholder && captureControls == nil
    }

    func presentCapture(id: UUID, content: AnyView, actions: AnyView? = nil, height: CGFloat,
                        takeFocus: Bool, closeOnCollapse: Bool, fallback: @escaping () -> Void,
                        close: @escaping () -> Void, dismiss: @escaping () -> Void,
                        hover: @escaping (Bool) -> Void) -> Bool {
        guard acceptsSystemFeedback, NotchSupport.routes(.capture) else { return false }
        let keepOpen = expanded && pinned
        captureID = id
        captureContentHeight = height
        captureContent = content
        captureActions = actions
        captureFallback = fallback
        captureClose = close
        captureDismiss = dismiss
        captureHover = hover
        captureClosesOnCollapse = closeOnCollapse
        open(.captures, pinned: keepOpen,
             takeFocus: takeFocus, feedback: false)
        captureHover?(inside)
        return true
    }

    func updateCaptureHeight(id: UUID, height: CGFloat) {
        guard captureID == id, captureContent != nil, height.isFinite, height > 0,
              captureContentHeight != height else { return }
        captureContentHeight = height
        refreshPresentation()
    }

    func isCaptureVisible(id: UUID) -> Bool {
        acceptsSystemFeedback && expanded && selected == .captures
            && !showingAppPanel && !showingSections && !showingCommandBar && selectedMetric == nil
            && captureControls == nil && captureID == id && captureContent != nil
    }

    func removeCapture(id: UUID) {
        guard captureID == id else { return }
        clearCapture()
        if expanded, selected == .captures, !showingSections, !showingCommandBar {
            if pinned { refreshPresentation() }
            else { collapse() }
        }
    }

    private func clearCapture() {
        captureID = nil
        captureContent = nil
        captureActions = nil
        captureContentHeight = nil
        captureFallback = nil
        captureClose = nil
        captureDismiss = nil
        captureHover = nil
        captureClosesOnCollapse = false
    }

    /// Persistent captures must detach before their close callback runs so a
    /// replaced island surface cannot be collapsed again by that callback.
    /// Timed captures remain attached to their existing dismissal timer.
    private func detachCaptureIfClosingOnCollapse() -> (() -> Void)? {
        guard captureClosesOnCollapse else { return nil }
        let close = captureClose
        clearCapture()
        return close
    }

    private func mutatePresentation(transitionContent: NotchContentTransition = .none, _ change: () -> Void) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction, change)
        refreshPresentation(transitionContent: transitionContent)
    }

    private func finishMusicDeparture() {
        musicDepartureWork?.cancel(); musicDepartureWork = nil
        guard departingMusic != nil else { return }
        departingMusic = nil
        if windowHost?.departsContent == true { windowHost?.finishDeparture() }
    }

    private func compactMusicTransition(_ requested: NotchContentTransition, animated: Bool) -> NotchContentTransition {
        let musicVisible = compactMusicIsVisible
        let canKeepDeparting = !musicVisible && compactActivity == nil && !expanded && !peeking
            && notice == nil && !dragPlaceholder && captureControls == nil
        if departingMusic != nil {
            if canKeepDeparting && requested == .none && animated
                && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { return .none }
            musicDepartureWork?.cancel(); musicDepartureWork = nil
            departingMusic = nil
            // A new presentation must replace the departure's forward-filled mask.
            return requested == .none ? (animated ? .reveal : .replace) : requested
        }
        guard requested == .none, animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              panel?.isVisible == true, let presentedMusic, !musicVisible else { return requested }
        if canKeepDeparting {
            // A held track is the one on screen.
            departingMusic = heldMusic ?? presentedMusic
            return .depart
        }
        // Another compact activity took the same place as the disappearing track.
        return !expanded && !peeking && compactActivity != nil && notice == nil ? .replace : requested
    }

    private func rememberPresentedMusic(playback: NowPlayingPlayback?, artwork: NSImage?, tint: NowPlayingArtworkTint?) {
        guard compactMusicIsVisible, panel?.isVisible == true, let playback else {
            presentedMusic = nil
            // Whatever hid the strip ends the hold; it comes back with the live song.
            if heldMusic != nil { heldMusic = nil }
            return
        }
        // A strip naming its song leaves with its name, and a held song with
        // what it showed through a reading without one.
        var shown = musicStripSnapshot(for: NotchCompactMusicSnapshot(playback: playback, artwork: artwork,
                                                                      tint: tint, geometry: compactActivityGeometry))
        shown.namedWing = namedMusicWings?.leading
        shown.namesSong = musicStripNamesSong
        presentedMusic = shown
    }

    func refreshPresentation(animated: Bool = true, transitionContent: NotchContentTransition = .none) {
        // A notice with a new reading, or the music strip naming its song,
        // fits its new width in place.
        let fitsInPlace = noticeFitsInPlace && notice != nil && !noticeExpanded
            || musicStripFitsInPlace && compactMusicIsVisible
        noticeFitsInPlace = false
        musicStripFitsInPlace = false
        // SwiftUI reports no exit from a view it removes, so whatever takes
        // the strip's place ends the part under the pointer. A name and a held
        // song stay through a notice or an opening while the pointer does, and
        // a pointer left elsewhere as the island closes never reports leaving.
        var releasedMusicStrip = false
        if !compactMusicIsVisible {
            musicNamingWork?.cancel(); musicNamingWork = nil
            if musicStripPointer != nil { musicStripPointer = nil }
            if !(inside && windowHost?.containsHover(NSEvent.mouseLocation) == true) {
                releasedMusicStrip = endMusicStripHover(leaving: true)
            }
        }
        // SwiftUI reports no exit from a Join icon it removes.
        if calendarJoinHovered, compactActivity != .calendar { calendarJoinHovered = false }
        // The menus' room follows the strip once this refresh is done, as
        // measuring it can refresh again.
        defer { if releasedMusicStrip { syncMenuSpaceMonitoring() } }
        syncMascotKeepAwake()
        syncMascotAgents()
        syncMascotPerch()
        syncMascotDesktop()
        activitySelection.reconcile(available: compactActivities)
        if fullscreenCompact {
            finishMusicDeparture()
            presentedMusic = nil
        }
        syncHiddenHoverMonitoring()
        syncHostedStatusMonitoring()
        // Closing, or a notice ending, can leave the island at rest away from
        // a pointer that has not moved since; it follows it then. The copies
        // on other displays follow what it shows closed.
        defer {
            schedulePointerFollow()
            syncMirrors()
            flushMascotReaction()
            mascotRestedInView = mascotRestsInView && !expanded && !hiddenUntilHover
            syncBlurBackdrop()
        }
        if hiddenUntilHover || (captureControls != nil && captureSelectionInProgress) {
            finishMusicDeparture()
            presentedMusic = nil
            // Hiding the strip ends a hold, as rememberPresentedMusic does, so
            // a song held as it ended never comes back over the next one.
            if heldMusic != nil { heldMusic = nil }
            if hiddenUntilHover { windowHost?.hide(animated: animated, transitionContent: transitionContent) }
            else { windowHost?.hide(animated: false) }
            removeScreenEdgeClickMonitors()
            return
        }
        // Floating below the menu bar with nothing to show, nothing is drawn
        // until the pointer reaches the strip under the bar.
        if floatingRestHidden {
            finishMusicDeparture()
            presentedMusic = nil
            if heldMusic != nil { heldMusic = nil }
            if hiddenAtRestInFullscreen { windowHost?.vanish(animated: animated) }
            else { windowHost?.hide(animated: animated, transitionContent: transitionContent) }
            removeScreenEdgeClickMonitors()
            return
        }
        // The companion alone below the bar stands on nothing.
        windowHost?.setClearSurface(floatsWithCompanionOnly)
        let open = expanded || peeking || notice != nil || dragPlaceholder || captureControls != nil
        guard open || (!hiddenAtRestInFullscreen && (geometry.isNotched || geometry.compactSideRoom != nil)) else {
            finishMusicDeparture()
            presentedMusic = nil
            if heldMusic != nil { heldMusic = nil }
            windowHost?.hide(animated: animated, transitionContent: transitionContent)
            removeScreenEdgeClickMonitors()
            return
        }
        let access = NotchQuickAccessConfiguration.current()
        let size = surfaceSize
        let contentTransition = compactMusicTransition(transitionContent, animated: animated)
        if captureControls == nil {
            // A simulated cutout yields to the menu bar when it reappears in full screen.
            let rests = restingMenuSpaceFrame != nil
            let level = NotchSupport.yieldsToMenuBar(fullscreen: hiddenInFullscreen, notched: geometry.isNotched,
                                                     coversMenus: NotchSupport.coversMenus(),
                                                     inUse: expanded || dragPlaceholder)
                ? NotchPanel.fullscreenLevel : (rests ? NotchPanel.restingLevel : NotchPanel.normalLevel)
            panel?.setPresentationLevel(level)
        }
        // Preferences can change computed dimensions without publishing a
        // service property. Update SwiftUI's layout along with the native host.
        if let windowHost, windowHost.targetSize != size { objectWillChange.send() }
        windowHost?.setOutline(enabled: !fullscreenCompact && UserDefaults.standard.bool(forKey: DefaultsKey.notchOutlineEnabled),
                               color: compactActivityIsVisible && compactActivity == .timer ? .systemOrange : .white)
        windowHost?.setRestingGlass(NotchRestingGlass.drawn(enabled: NotchRestingGlass.isEnabled(),
                                                            commandBarOpen: expanded && showingCommandBar))
        // Something else took the place the stand-in was headed for, as music
        // arriving while the island closes: it goes now rather than stand
        // over what came instead.
        if mascotBridging, !mascotBridgeTargetShows { endMascotBridgeNow(fading: true) }
        // An activity takes the companion's place at rest: it fades out ahead
        // of the strip coming in, unless it stays to react over the strip.
        if mascotRestedInView, compactActivity != nil, !mascotLingers,
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NotificationCenter.default.post(name: .notchMascotRestYields, object: nil)
        }
        let belowBar = expanded || peeking || dragPlaceholder || noticeExpanded
            || (captureControls != nil && !captureControlsCollapsed) || showsCompactActivityPicker
        var presented = (expanded ? expandedGeometry : geometry).forPresentation(expanded: belowBar)
        presented.surfaceShift = surfaceShift
        windowHost?.present(size: size, geometry: presented, animated: animated,
                            transitionContent: contentTransition,
                            quickAccess: expanded && captureControls == nil && !showingCommandBar && !access.buttons.isEmpty
                                ? access : nil,
                            revealFromHidden: !hiddenInFullscreen && captureControls == nil
                                && (geometry.floatsBelowMenuBar || revealingFromAppFullscreen
                                    || UserDefaults.standard.bool(forKey: DefaultsKey.notchHideUntilHover)
                                    && UserDefaults.standard.bool(forKey: DefaultsKey.notchOpenOnHover)),
                            usesGlass: !fullscreenCompact && usesGlassSurface,
                            steady: fitsInPlace)
        syncRestingMousePolicy()
        // The selector lives in a separate full-screen panel. A floating
        // capsule may sit below the display edge, so publish the island's
        // actual bottom inset as the controls collapse or reopen.
        captureControls?.onCaptureControlsSurfaceChange?(
            geometry.screen, presented.floatingDrop + size.height)
        // Closing can shrink the island away from a pointer that has not moved,
        // with no boundary crossing to report it. Only a pointer still over the
        // island may keep its next approach from opening it.
        if windowHost?.containsHover(NSEvent.mouseLocation) != true { hoverState.update(pointerInside: false) }
        let activationRect: CGRect
        if captureControls != nil {
            activationRect = captureControlsCollapsed ? CGRect(origin: .zero, size: size) : .zero
        } else if stripNotice != nil || dragPlaceholder {
            activationRect = .zero
        } else if showsCompactActivityPicker {
            let strip = compactActivityGeometry.compactActivitySize
            activationRect = compactActivityGeometry.activationArea(
                in: strip, hasHeader: false, compactActivity: true)
                .offsetBy(dx: (size.width - strip.width) / 2, dy: 0)
        } else {
            activationRect = (expanded ? expandedGeometry : compactActivityIsVisible ? compactActivityGeometry : geometry)
                .activationArea(in: size, hasHeader: expanded || peeking, compactActivity: compactActivityIsVisible, expandedHeader: expanded)
                // Over the camera, wherever a strip reaching to one side puts it.
                .offsetBy(dx: -surfaceShift, dy: 0)
        }
        let text = FeatureStrings.notch(L10n.shared.language)
        windowHost?.setActivationArea(activationRect, title: expanded ? text.collapse : text.open,
            willPress: { [weak self] in
                guard let self else { return }
                self.hoverWork?.cancel()
                // Playing, pausing, or joining from a capsule control opens
                // nothing, so hover carries on under the activation button.
                if !(self.geometry.floats && (self.musicStripShowsControl || self.calendarStripJoinsOnActivate)) {
                    self.hoverState.close(pointerInside: true)
                }
            }, activate: { [weak self] in
                guard let self else { return }
                if self.captureControls != nil { self.expandCaptureControls() }
                // The capsule's button covers its music bars too, which play or pause there.
                else if self.geometry.floats, self.musicStripShowsControl { self.toggleMusicStripSong() }
                // Same overlay covers Join: a rest on the icon joins in place.
                else if self.geometry.floats, self.calendarStripJoinsOnActivate { self.joinCountdownMeeting() }
                else if !self.expanded, self.compactActivity == .calendar {
                    self.openCountdownEvent()
                } else { self.toggle() }
            })
        windowHost?.setCompanionGrab(grabs: { [weak self] point in self?.mascotGrabbable(at: point) ?? false },
                                     drag: { [weak self] grab in self?.mascotGrab(grab) })
        // A move between displays brings the window back on the next turn, once
        // what it shows has been drawn for the display it landed on. Ordering
        // it in here would flash the shape it had on the display it left.
        if panel?.isVisible != true, mirrorHeldForArrival == nil { panel?.orderFrontRegardless() }
        let music = NowPlayingService.shared
        rememberPresentedMusic(playback: music.playback, artwork: music.artworkImage, tint: music.artworkTint)
        if contentTransition == .depart {
            if windowHost?.departsContent == true {
                let work = DispatchWorkItem { [weak self] in self?.finishMusicDeparture() }
                musicDepartureWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + NotchMotion.departureHidden, execute: work)
            } else { finishMusicDeparture() }
        }
        syncScreenEdgeClicks()
    }

    private func syncHiddenHoverMonitoring() {
        if fullscreenCompact, !hoverOpeningEnabled {
            hoverWork?.cancel(); hoverWork = nil
            removeHoverExitMonitors()
        }
        // The empty floating island, the companion alone below the bar, and
        // an island hidden in full screen also answer there.
        guard running, !suspended,
              watchesHiddenHover || floatsWithNothingToShow || floatsWithCompanionOnly,
              windowHost != nil else {
            removeHiddenHoverMonitors()
            return
        }
        guard hiddenHoverMonitors.isEmpty else { return }
        // The window is ordered out, so native tracking areas cannot see entry.
        // Observe movement without intercepting the menu bar or polling at rest.
        if let token = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] _ in
            self?.hiddenHoverMoved()
        }) { hiddenHoverMonitors.append(token) }
        if let token = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved, handler: { [weak self] event in
            self?.hiddenHoverMoved()
            return event
        }) { hiddenHoverMonitors.append(token) }
    }

    /// This monitor hears every move on every display; a move far from the
    /// island with nothing under way skips the hover path (`NotchHiddenHover`).
    private func hiddenHoverMoved() {
        let pending = NotchHiddenHover.Pending(
            inside: inside, emphasized: hoverEmphasized, suppressed: hoverState.suppressed,
            capture: captureHover != nil, captureControls: captureControls != nil,
            hoverWork: hoverWork?.isCancelled == false, exitWatch: !hoverExitMonitors.isEmpty)
        let reach = NotchHiddenHover.reach(collapsed: geometry.frame(for: geometry.collapsed),
                                           strip: geometry.floatingHoverStrip,
                                           // A window ordered out keeps its old frame, maybe on another display.
                                           window: panel?.isVisible == true ? panel?.frame : nil,
                                           children: panel?.childWindows?.filter(\.isVisible).map(\.frame) ?? [])
        if NotchHiddenHover.skips(NSEvent.mouseLocation, reach: reach, pending: pending) { return }
        hover(true)
    }

    private func removeHiddenHoverMonitors() {
        hiddenHoverMonitors.forEach(NSEvent.removeMonitor)
        hiddenHoverMonitors.removeAll()
    }

    /// Movement is watched only while the island can follow the pointer to
    /// another display, and each event only checks whether it left the
    /// island's display; nothing polls at rest.
    private func syncPointerFollowing() {
        guard running, !suspended, followsPointer, windowHost != nil, NSScreen.screens.count > 1 else {
            removePointerMonitors()
            return
        }
        guard pointerMonitors.isEmpty else { return }
        // A drag moves the pointer without mouse-moved events.
        let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        if let token = NSEvent.addGlobalMonitorForEvents(matching: moves, handler: { [weak self] _ in
            self?.schedulePointerFollow()
        }) { pointerMonitors.append(token) }
        if let token = NSEvent.addLocalMonitorForEvents(matching: moves, handler: { [weak self] event in
            self?.schedulePointerFollow()
            return event
        }) { pointerMonitors.append(token) }
    }

    private func removePointerMonitors() {
        pointerMonitors.forEach(NSEvent.removeMonitor)
        pointerMonitors.removeAll()
        pointerFollowWork?.cancel(); pointerFollowWork = nil
    }

    /// Only a closed island moves. A file dragged toward it brings the drop
    /// area along, so the file can land on either display; an open page, a
    /// notice or a drag out of the island stays where it is.
    private var canFollowPointer: Bool {
        // A song held for its New track notice keeps its old display's geometry.
        !expanded && !peeking && notice == nil && captureControls == nil && !heldDrag
            && !choosingFileDropDestination && !keepsWorkingSurface && heldMusic == nil
    }

    private func schedulePointerFollow() {
        guard followsPointer, windowHost != nil else { return }
        guard !NSMouseInRect(NSEvent.mouseLocation, geometry.screen, false) else {
            pointerFollowWork?.cancel(); pointerFollowWork = nil
            return
        }
        guard pointerFollowWork == nil, canFollowPointer else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pointerFollowWork = nil
            // A closing island finishes on the display it closed on.
            self.windowHost?.whenSettled { [weak self] in self?.followPointer() }
        }
        pointerFollowWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.pointerFollowDelay, execute: work)
    }

    private func followPointer() {
        // Mission Control spans the displays; the island moves once it is back.
        guard running, !suspended, followsPointer, canFollowPointer,
              windowHost?.isConcealedForMissionControl == false,
              let screen = NSScreen.withMouse, screen.notchDisplayID != displayID else { return }
        move(to: screen)
    }

    private func move(to screen: NSScreen) {
        guard let host = windowHost else { return }
        let destination = screen.notchDisplayID
        screenEdgePress = nil
        // On screen now: a copy has to be underneath before this window leaves,
        // or the display it leaves blinks empty, and the window server would
        // stretch it across to the display the pointer entered.
        let reveal = host.canRelocateOnScreen()
        relocationTicket += 1
        let ticket = relocationTicket
        let origin = displayID
        displayID = destination
        mirrorHeldForArrival = reveal ? destination : nil
        if reveal {
            // Keep the copy on the display being entered until this window is
            // drawn for it. The copy on the display being left goes underneath.
            syncMirrors()
            guard relocationTicket == ticket, windowHost === host else { return }
            // Only the copy that was covered. The one on the display being
            // entered is already drawing its wave; laying it out again flickers it.
            if let origin { holdMusicWave(on: origin) }
            _ = host.orderOutForRelocation()
        } else {
            releaseMusicWave()
        }
        guard relocationTicket == ticket, windowHost === host else { return }
        updateScreen()
        guard relocationTicket == ticket, windowHost === host else { return }
        // Preferences or a disconnected display may choose a different screen.
        if reveal { mirrorHeldForArrival = displayID }
        // The menu space measured so far belongs to the display it left.
        invalidateMenuSpace()
        syncVisibleConsumers()
        refreshPresentation(animated: false)
        guard reveal, relocationTicket == ticket, windowHost === host else { return }
        let arrival = displayID
        // SwiftUI draws the new display's shape at the end of this turn, while
        // the window is still out. It comes back on the next one, over the copy.
        let work = DispatchWorkItem { [weak self, weak host] in
            guard let self, let host, self.relocationTicket == ticket, self.windowHost === host else { return }
            guard self.running, !self.suspended else {
                self.cancelRelocation()
                host.hide(animated: false)
                host.cancelRelocation()
                self.syncMirrors()
                return
            }
            // A screen can disappear before its debounced notification runs.
            // Settle on the currently selected screen, or let teardown cancel us.
            let missing = !NSScreen.screens.contains { $0.notchDisplayID == self.displayID }
            if missing {
                self.updateScreen()
                guard self.relocationTicket == ticket, self.windowHost === host else { return }
                self.invalidateMenuSpace()
                self.syncVisibleConsumers()
            }
            if missing || self.displayID != arrival {
                self.mirrorHeldForArrival = self.displayID
                self.refreshPresentation(animated: false)
                guard self.relocationTicket == ticket, self.windowHost === host else { return }
            }
            // Take the bars already on that display, then cover them. Hiding
            // the copy while it still holds its wave keeps those bars from
            // falling to dots on the way out.
            self.matchMusicWave()
            guard self.relocationTicket == ticket, self.windowHost === host else { return }
            host.orderFrontForRelocation()
            guard self.relocationTicket == ticket, self.windowHost === host else { return }
            self.mirrorHeldForArrival = nil
            self.keepMusicWave()
            self.syncMirrors()
            guard self.relocationTicket == ticket, self.windowHost === host else { return }
            self.releaseMusicWave()
            self.syncScreenEdgeClicks()
        }
        DispatchQueue.main.async(execute: work)
    }

    private func cancelRelocation() {
        relocationTicket += 1
        mirrorHeldForArrival = nil
        releaseMusicWave()
    }

    /// The copy on `id` draws the wave before it is uncovered. A newer move
    /// takes the hold over; this one lets it go.
    private func holdMusicWave(on id: CGDirectDisplayID) {
        guard let mirror = mirrors[id], mirror.model.shown else { return }
        mirror.host.holdWave()
    }

    /// The window that is about to cover this display repeats the bars the
    /// copy there is already showing.
    private func matchMusicWave() {
        guard let id = displayID, let mirror = mirrors[id], mirror.model.shown else { return }
        windowHost?.matchWave(from: mirror.host.panel.contentView)
    }

    /// The copy about to leave this display keeps its bars through the hide.
    private func keepMusicWave() {
        guard let id = displayID, let mirror = mirrors[id] else { return }
        mirror.host.keepWave()
    }

    private func releaseMusicWave() {
        for mirror in mirrors.values { mirror.host.releaseWave() }
    }

    /// A new song's title shows in the capsule for a few seconds, then the
    /// capsule keeps only the cover and the bars.
    /// `again` names the playing song once more, as the pointer comes onto
    /// the island, and starts its few seconds over before the bars return.
    private func nameCapsuleSong(again: Bool = false) {
        // The song held for the next one's notice is the one that ended; the
        // next song is named once the notice lets it go. With New track off
        // it keeps to the cover and the bars from the start, as the notched
        // strip does.
        guard heldMusic == nil, NotchSupport.routes(.track) else { return }
        if again {
            guard NowPlayingService.shared.playback?.isPlaying == true,
                  NotchMusicVisualizerMode.current() != .title,
                  compactActivity == .music || restingCenterText != nil,
                  // The dancing companion is the point of the strip now: naming
                  // the song would fold it away as the pointer arrives.
                  !musicStripHasDancer else { return }
        }
        musicTitleWork?.cancel()
        // With only the visualizer, the bars come at once.
        guard again || NotchMusicVisualizerSupport.namesNewSong(NotchMusicVisualizerMode.current()) else {
            musicTitleWork = nil
            if capsuleMusicTitleShown { capsuleMusicTitleShown = false; refreshCapsuleMusic() }
            return
        }
        capsuleMusicTitleShown = true
        refreshCapsuleMusic()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.musicTitleWork = nil
            self.capsuleMusicTitleShown = false
            self.refreshCapsuleMusic()
        }
        musicTitleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NotchMusicVisualizerSupport.titleSeconds(), execute: work)
    }

    /// Reads the capsule's middle once a second while a preference asks for
    /// one and a capsule can show it: this island floating, or a copy on
    /// another display that floats. A notch keeps its camera there, so on a
    /// notched Mac alone nothing runs. Only redraws the strip's width when
    /// the reading needs it.
    private func syncCapsuleCenter() {
        let capsuleShows = geometry.floats
            || (showsOnAllDisplays && NSScreen.screens.contains { baseGeometry(for: $0).floats })
        guard NotchCapsuleCenterSupport.runsTimer(center: NotchCapsuleCenter.current(), running: running,
                                                  suspended: suspended, capsuleShows: capsuleShows) else {
            capsuleCenterTimer?.invalidate(); capsuleCenterTimer = nil
            // While suspended the presentation is torn down and clears it.
            if !suspended { showCapsuleCenter(nil) }
            return
        }
        if capsuleCenterTimer == nil {
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.updateCapsuleCenter() }
            timer.tolerance = 0.2
            RunLoop.main.add(timer, forMode: .common)
            capsuleCenterTimer = timer
        }
        updateCapsuleCenter()
    }

    private func updateCapsuleCenter() {
        let language = L10n.shared.language
        let track = NowPlayingService.shared.playback?.track
        let unit = TemperatureUnit(rawValue: UserDefaults.standard.string(forKey: DefaultsKey.temperatureUnit) ?? "") ?? .celsius
        let now = Date()
        let support = NotchCapsuleCenterSupport.self
        let strings = FeatureStrings.notchCapsuleCenter(language)
        let metricText = support.multiMetric(NotchCapsuleMetric.currentList(),
                                             snapshot: SystemMonitor.shared.snapshot, unit: unit, strings: strings)
        let text = support.text(center: NotchCapsuleCenter.current(),
                                song: support.song(title: track?.title, artist: track?.artist),
                                metric: metricText,
                                clock: support.clock(now, locale: language.formattingLocale()),
                                snapshot: SystemMonitor.shared.snapshot, unit: unit,
                                carouselMetrics: NotchCapsuleMetric.carouselList(),
                                now: now, strings: strings)
        showCapsuleCenter(text)
    }

    private func showCapsuleCenter(_ text: String?) {
        guard text != capsuleCenterText else { return }
        let measure = { (text: String?) in text.map(NotchCapsuleLayout.centerWidth) ?? 0 }
        let resizes = measure(text) != measure(capsuleCenterText)
        capsuleCenterText = text
        guard resizes else { return }
        if compactActivity == nil {
            // A capsule at rest grows around the reading, or gives it back.
            if geometry.floats && idleContent == .none { refreshPresentation() }
        } else {
            refreshCapsuleMusic()
        }
    }

    /// The visualizer's preferences changed: the capsule fits what it shows now.
    func musicVisualizerChanged() {
        refreshCapsuleMusic()
    }

    /// A capsule is as wide as what it shows of the song, here or on another display.
    private func refreshCapsuleMusic() {
        // A capsule resting with the song beside the companion fits the name or the bars.
        if compactActivity == nil, geometry.floats, restingCenterText != nil {
            refreshPresentation()
            return
        }
        guard compactActivity == .music,
              geometry.floats || mirrors.values.contains(where: { $0.model.geometry.floats }) else { return }
        refreshPresentation()
    }

    // MARK: The closed music strip under the pointer

    /// Whether the closed music strip answers the pointer on `part` itself.
    /// Hovering must not open the island over it, which would show the song
    /// and its buttons anyway. The activity picker, which takes the place of
    /// that opening while several activities run, keeps the bars' button, but
    /// the strip at its top has no room to name the song.
    func musicStripAnswers(_ part: NotchMusicStripPart) -> Bool {
        guard compactMusicIsVisible, !hiddenUntilHover else { return false }
        if showsCompactActivityPicker { return part == .bars }
        // The companion dancing at the strip's end keeps it visible: resting
        // on the cover names nothing, so the bars and the companion stay put.
        if part == .cover, musicStripHasDancer { return false }
        guard UserDefaults.standard.bool(forKey: DefaultsKey.notchOpenOnHover) else { return true }
        // A preview opens over a strip without wings, as a capsule's is where
        // the menus leave it little room.
        return !UserDefaults.standard.bool(forKey: DefaultsKey.notchHoverExpands)
            && compactActivityGeometry.compactActivityWingWidth > 0
    }

    /// The strip shows the song's name for the pointer resting on its cover.
    var musicStripNamesSong: Bool {
        musicStripNamed && musicStripAnswers(.cover)
    }

    /// Whether the floating capsule's music strip hosts a dancing companion.
    var musicStripHasDancer: Bool {
        guard geometry.floats, compactActivity == .music, !expanded, !peeking, !dragPlaceholder,
              !hiddenUntilHover, !mascotOnDesktop,
              NotchMascotSupport.isEnabled(), NotchMusicVisualizerSupport.companionDances() else { return false }
        let mode = NotchMusicVisualizerMode.current()
        let playback = NowPlayingService.shared.playback
        let playing = playback?.isPlaying == true
        return mode != .title && playing && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// The companion dancing at the end of the floating capsule's music strip.
    /// While it is there the song's name stays away: naming it folds the bars
    /// away, and the companion with them, where the pointer cannot reach it.
    var musicStripDancerShown: Bool {
        guard musicStripHasDancer, !musicStripShowsControl else { return false }
        let mode = NotchMusicVisualizerMode.current()
        let playback = NowPlayingService.shared.playback
        let playing = playback?.isPlaying == true
        // A name from the song's arrival or from the pointer hides the bars,
        // and so the companion; a paused song is named instead of visualized.
        let named = capsuleMusicTitleShown || musicStripNamed
            || NotchMusicVisualizerSupport.namesPaused(mode: mode, playing: playing)
        return NotchMusicVisualizerSupport.shows(
            mode: mode, named: named, playing: playing,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    /// Where the dancing companion stands on screen, while it is there to be
    /// picked up and taken to the desktop.
    var musicStripDancerFrame: CGRect? {
        guard musicStripHasDancer else { return nil }
        let strip = compactStripSize(for: .music)
        let side = min(NotchCapsuleLayout.barsWidth, NotchCapsuleLayout.artworkSide(geometry))
        let inset = NotchCapsuleLayout.side(geometry) + NotchCapsuleLayout.endPadding
        let center = CGPoint(x: geometry.screen.midX + strip.width / 2 - inset - side / 2,
                             y: geometry.screen.maxY - geometry.floatingDrop - strip.height / 2)
        return CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)
    }

    /// Beside a camera, the sides of a strip naming its song: the words and
    /// the cover on the camera's left, the bars alone on its right. Nil while
    /// it shows only the cover and the bars, or already shows the song.
    var namedMusicWings: NotchNoticeWings? {
        guard musicStripNamesSong, !geometry.floats else { return nil }
        // The song the strip shows, which may still be the one a skip left.
        let live = NowPlayingService.shared.playback
        let track = (heldMusic ?? musicStripStandIn(for: live))?.playback.track ?? live?.track
        return NotchMusicStripLayout.namedWings(title: track?.title, artist: track?.artist, geometry: compactActivityGeometry,
                                                room: geometry.compactSideRoom ?? 0)
    }

    /// Whether a reading is the song paused from the strip's button, or one
    /// from its player without a name, which some players send for a moment.
    private func musicStripHolds(context: NowPlayingPlaybackContext?, player: Int32?) -> Bool {
        guard let held = musicStripHeldSong else { return false }
        return context.map { $0 == held } ?? (player == held.pid)
    }

    /// The held song, which the strip shows whole in place of a reading from
    /// its player without a name, so neither its words, cover nor width change.
    func musicStripStandIn(for playback: NowPlayingPlayback?) -> NotchCompactMusicSnapshot? {
        guard let playback, playback.commandContext == nil,
              musicStripHolds(context: nil, player: playback.track.appPID) else { return nil }
        return musicStripHeldMusic
    }

    /// What the strip shows for `reading`. The held song's own readings keep
    /// what stands in for it current.
    private func musicStripSnapshot(for reading: NotchCompactMusicSnapshot) -> NotchCompactMusicSnapshot {
        guard let held = musicStripHeldSong else { return reading }
        if reading.playback.commandContext == held { musicStripHeldMusic = reading }
        return musicStripStandIn(for: reading.playback) ?? reading
    }

    /// A strip beside a camera naming its song fits the name it shows now in place.
    private func fitNamedMusicStrip() {
        guard musicStripNamesSong, !geometry.floats else { return }
        musicStripFitsInPlace = true
        refreshPresentation()
    }

    /// The bars show the play or pause button: the pointer rests on them, the
    /// strip shows the song playing now, and its player takes the command.
    var musicStripShowsControl: Bool {
        musicStripPointer == .bars && musicStripAnswers(.bars) && heldMusic == nil && musicStripCanToggle
    }

    /// The strip's song can take play or pause.
    private var musicStripCanToggle: Bool {
        NowPlayingService.shared.canPerform(.toggle)
    }

    /// The strip reports the pointer resting on its cover or its bars, or
    /// leaving them. A rest on the cover names the song after a moment.
    func hoverMusicStrip(_ part: NotchMusicStripPart, entered: Bool) {
        guard entered else {
            if musicStripPointer == part { musicStripPointer = nil }
            if part == .cover { musicNamingWork?.cancel(); musicNamingWork = nil }
            return
        }
        guard musicStripAnswers(part) else { return }
        if musicStripPointer != part { musicStripPointer = part }
        guard part == .cover, !musicStripNamed, musicNamingWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.musicNamingWork = nil
            guard self.inside, self.musicStripPointer == .cover, self.musicStripAnswers(.cover) else { return }
            self.musicStripNamed = true
            self.musicStripFitsInPlace = true
            if self.geometry.floats { self.refreshCapsuleMusic() } else { self.refreshPresentation() }
            self.syncHoverExitMonitoring(entered: true, point: NSEvent.mouseLocation)
        }
        musicNamingWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NotchMusicStripLayout.namingDelay, execute: work)
    }

    /// Leaving the island, or the strip giving way while the pointer is off
    /// the island, takes back what the strip showed for the pointer and lets a
    /// song paused from its button go, as any paused song goes. So does tearing
    /// the island down. A name left from an earlier visit goes as the pointer
    /// returns. True when the strip changes, for the caller's refresh to fit it.
    private func endMusicStripHover(leaving: Bool) -> Bool {
        var changed = false
        if leaving {
            musicNamingWork?.cancel(); musicNamingWork = nil
            if musicStripPointer != nil { musicStripPointer = nil }
            if musicStripHeldSong != nil { musicStripHeldSong = nil; musicStripHeldMusic = nil; changed = true }
        }
        if musicStripNamed { musicStripNamed = false; changed = true }
        return changed
    }

    /// A click on the strip's bars while they show the button plays or pauses
    /// the song in place. Anywhere else it opens the island on the song.
    func activateMusicStrip() {
        guard musicStripShowsControl else { openActivity(.music); return }
        toggleMusicStripSong()
    }

    /// Plays or pauses the strip's song where it stands. False when its
    /// player cannot take the command.
    @discardableResult
    func toggleMusicStripSong() -> Bool {
        let music = NowPlayingService.shared
        guard heldMusic == nil, musicStripCanToggle, let playback = music.playback else { return false }
        let playing = musicStripRequest ?? playback.isPlaying
        // A command still on its way keeps the button, and a click meanwhile only waits for it.
        guard music.send(.toggle, context: playback.commandContext) else { return false }
        // Paused under the pointer, the song stays for the button to play it
        // again, and it keeps staying while the player takes the word back.
        if playing && inside {
            musicStripHeldSong = playback.commandContext
            musicStripHeldMusic = presentedMusic
            syncHoverExitMonitoring(entered: true, point: NSEvent.mouseLocation)
        }
        // Only a player the island writes to directly answers fast enough to
        // show its word early. A slower path waits for the player.
        guard playback.canSendCommandsDirectly else { return true }
        musicStripRequest = !playing
        musicRequestWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.endMusicStripRequest() }
        musicRequestWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
        return true
    }

    private func endMusicStripRequest() {
        musicRequestWork?.cancel(); musicRequestWork = nil
        if musicStripRequest != nil { musicStripRequest = nil }
    }

    /// Another song or player takes over: what a click asked of the last one,
    /// and its hold on the island, end with it. A player can drop the song's
    /// name for a moment, which reads as no recording, and give the same song
    /// back as a new one, which keeps the hold.
    private func endMusicStripSong(_ playback: NowPlayingPlayback?) {
        endMusicStripRequest()
        guard let held = musicStripHeldSong, playback?.commandContext != held else { return }
        if let playback, playback.track.appPID == held.pid {
            guard let context = playback.commandContext else { return }
            let shown = musicStripHeldMusic?.playback.track
            if playback.track.title == shown?.title, playback.track.artist == shown?.artist {
                musicStripHeldSong = context
                return
            }
        }
        musicStripHeldSong = nil
        musicStripHeldMusic = nil
        syncMenuSpaceMonitoring()
        refreshPresentation()
    }

    // MARK: Every display

    /// The closed island as another display draws it, in a window of its own.
    private struct NotchMirror {
        let host: NotchWindowHost
        let model: NotchMirrorModel

        init(host: NotchWindowHost, model: NotchMirrorModel) {
            self.host = host
            self.model = model
            // A copy only changes its own glass. Opening or moving the island
            // belongs to its activation button.
            host.setHoverHandler { [weak host, weak model] entered in
                host?.setPointerOver(entered && model?.shown == true)
            }
        }

        func markHidden() {
            model.shown = false
            host.setPointerOver(false)
        }

        func close() {
            markHidden()
            host.close()
        }
    }

    /// With the island on every display, it follows the pointer as it does
    /// when it only follows it, and each other display shows a copy of what
    /// it shows closed. The copies are drawn for their own displays, a
    /// capsule or a notch, and they do not open on hover or receive notices.
    private func syncMirrors() {
        guard showsOnAllDisplays, running, !suspended, windowHost != nil else { closeMirrors(); return }
        let screens = NSScreen.screens
        for (id, mirror) in mirrors where !screens.contains(where: { $0.notchDisplayID == id }) {
            mirror.close()
            mirrors[id] = nil
            mirrorsHiddenByApp.remove(id)
        }
        let activity = compactActivity
        // An island hidden until the pointer reaches it hides its copies as
        // well, unless it shows the activity they would draw.
        let hidesAtRest = NotchSupport.hidesUntilHover() && (activity == nil || !NotchSupport.hiddenShowsActivity())
        let outline = UserDefaults.standard.bool(forKey: DefaultsKey.notchOutlineEnabled)
        for screen in screens {
            let id = screen.notchDisplayID
            var base: NotchGeometry?
            if id != displayID || id == mirrorHeldForArrival, !hidesAtRest, !fullscreenDisplays.contains(id) {
                var geometry = baseGeometry(for: screen)
                geometry.compactSideRoom = mirrorSideRoom(on: screen, geometry: geometry)
                if activity == nil {
                    let resting = mirrorSurface(on: geometry, activity: nil).size
                    if hostedStatusItemOverlaps(geometry.frame(for: resting), geometry: geometry, displayID: id) {
                        geometry.compactSideRoom = nil
                    }
                }
                // A simulated island needs the menus' room at rest, as the island does.
                // A copy floating below the bar shows only an activity or resting
                // content; the companion keeps to the island itself.
                let floatsEmpty = geometry.floatsBelowMenuBar && activity == nil && idleContent == .none
                    && restingCenterText == nil
                if (geometry.isNotched || geometry.compactSideRoom != nil) && !floatsEmpty {
                    // Keep the arriving copy only while it may still show.
                    // Fullscreen and hide-until-hover must also hide a held copy.
                    if id == mirrorHeldForArrival { continue }
                    base = geometry
                }
            }
            guard let base else {
                // A full-screen Space already slides the screen, so only an app's
                // own full screen eases its copy away.
                let byApp = id != displayID && fullscreenDisplays.contains(id) && !fullscreenSpaceDisplays.contains(id)
                if !byApp { mirrorsHiddenByApp.remove(id) }
                if let mirror = mirrors[id] {
                    if byApp { mirrorsHiddenByApp.insert(id) }
                    if mirror.model.shown {
                        mirror.markHidden()
                        mirror.host.hide(animated: byApp)
                    }
                }
                continue
            }
            let (strip, size) = mirrorSurface(on: base, activity: activity)
            let mirror = mirrors[id] ?? makeMirror(geometry: base, size: size)
            mirrors[id] = mirror
            mirror.host.panel.setPresentationLevel(activity == nil ? NotchPanel.restingLevel : NotchPanel.normalLevel)
            defer {
                if activity == nil {
                    mirror.host.yieldToHostedStatusItems(overlaps: {
                        hostedStatusItemOverlaps($0, geometry: base, displayID: id)
                    }, recheck: { [weak self] in self?.syncMirrors() })
                } else { mirror.host.setMouseEventsIgnored(false) }
            }
            if mirror.model.outline != outline || mirror.model.timerOutline != (activity == .timer) {
                mirror.model.outline = outline
                mirror.model.timerOutline = activity == .timer
                mirror.host.setOutline(enabled: outline, color: activity == .timer ? .systemOrange : .white)
            }
            mirror.host.setRestingGlass(NotchRestingGlass.isEnabled())
            let sharing: NSWindow.SharingType = NotchSupport.showsInCaptures() ? .readOnly : .none
            if mirror.host.panel.sharingType != sharing { mirror.host.panel.sharingType = sharing }
            let revealing = !mirror.model.shown
            // Where an app's full screen eased the copy away, it eases back in.
            let afterApp = revealing && mirrorsHiddenByApp.remove(id) != nil
            let previous = mirror.model.activity
            guard mirror.model.update(geometry: base, strip: strip, size: size, activity: activity) || revealing else { continue }
            mirror.model.shown = true
            // Shown at once where the island just left, so the two trade places.
            mirror.host.present(size: size, geometry: base, animated: !revealing || afterApp,
                                transitionContent: !revealing && previous != activity ? .replace : .none,
                                revealFromHidden: afterApp)
            mirror.host.setActivationArea(CGRect(origin: .zero, size: size),
                                          title: FeatureStrings.notch(L10n.shared.language).open,
                                          willPress: {}, activate: { [weak self] in self?.bringIsland(to: id) })
            defer {
                if revealing { mirror.host.setPointerOver(mirror.host.containsHover(NSEvent.mouseLocation)) }
            }
            guard !mirror.host.panel.isVisible else { continue }
            // Under the window that is about to leave, so that display keeps
            // an island when the window goes. In front, the copy would cover
            // it and the two would blink as they traded.
            if activity != nil, mirrorHeldForArrival != nil,
               let live = windowHost?.panel, live.isVisible, live.windowNumber > 0 {
                mirror.host.panel.order(.below, relativeTo: live.windowNumber)
            } else {
                mirror.host.panel.orderFrontRegardless()
            }
        }
    }

    /// A copy's closed surface: the strip of what the island shows, drawn
    /// for that display, or the island at rest there.
    private func mirrorSurface(on base: NotchGeometry, activity: NotchCompactActivity?) -> (strip: NotchGeometry, size: CGSize) {
        guard let activity else {
            if base.floats { return (base, restingCapsuleSize(on: base)) }
            return (base, base.restingSize(showsContent: idleContent != .none || mascotShows(on: base)
                                                 || mascotFriendRests(on: base)))
        }
        let companion = compactCompanion
        if base.floats { return (base, capsuleStripSize(for: activity, companion: companion, geometry: base)) }
        let strip = compactGeometry(for: activity, companion: companion, base: base)
        return (strip, strip.compactActivitySize)
    }

    /// Another display's menus are never measured. A copy covers them when
    /// the island may, or where there are none, and otherwise gives way.
    private func mirrorSideRoom(on screen: NSScreen, geometry: NotchGeometry) -> CGFloat? {
        let hasMenuBar = NSScreen.screensHaveSeparateSpaces || NSScreen.withMenuBar == screen
        guard NotchSupport.coversMenus() || !hasMenuBar || geometry.floatsBelowMenuBar else { return nil }
        return NotchMenuBarLayout.sideRoom(screen: geometry.screen, cameraWidth: geometry.cameraWidth,
                                           barHeight: geometry.menuBarHeight, occupied: [])
    }

    private func makeMirror(geometry: NotchGeometry, size: CGSize) -> NotchMirror {
        let model = NotchMirrorModel(geometry: geometry, size: size)
        let host = NotchWindowHost(content: AnyView(NotchMirrorView(service: self, mirror: model)),
                                   geometry: geometry, size: size,
                                   background: { AnyView(NotchWindowBackground(presentation: $0)) })
        host.panel.title = FeatureStrings.notch(L10n.shared.language).title
        return NotchMirror(host: host, model: model)
    }

    private func closeMirrors() {
        guard !mirrors.isEmpty else { return }
        mirrors.values.forEach { $0.close() }
        mirrors.removeAll()
        mirrorsHiddenByApp.removeAll()
    }

    /// Whether another display shows a copy of the closed island now.
    private var showsCopies: Bool { mirrors.values.contains { $0.model.shown } }

    /// Only the copies ask which displays are in full screen, and only when
    /// the island hides there; the island asks for its own display.
    private func updateFullscreenDisplays() {
        guard showsOnAllDisplays, UserDefaults.standard.bool(forKey: DefaultsKey.notchHideInFullscreen)
        else { fullscreenDisplays = []; fullscreenSpaceDisplays = []; return }
        let covered = NotchAppFullscreen.coveredDisplays()
        guard let topology = SpaceWindowBridge.topology() else {
            fullscreenDisplays = covered
            fullscreenSpaceDisplays = []
            return
        }
        let separate = NSScreen.screensHaveSeparateSpaces
        let displays = NSScreen.screens.map(\.notchDisplayID)
        fullscreenSpaceDisplays = Set(displays.filter { topology.isFullscreen(on: $0, separateSpaces: separate) })
        fullscreenDisplays = Set(displays.filter { fullscreenSpaceDisplays.contains($0) || covered.contains($0) })
    }

    /// A click on a copy brings the island to its display, open, closing it
    /// on the display it was open on.
    private func bringIsland(to id: CGDirectDisplayID) {
        guard running, !suspended, showsOnAllDisplays, id != displayID else { return }
        if expanded || peeking { collapse() }
        windowHost?.whenSettled { [weak self] in
            guard let self, self.running, !self.suspended, self.canFollowPointer,
                  let screen = NSScreen.screens.first(where: { $0.notchDisplayID == id }) else { return }
            self.move(to: screen)
            if self.compactActivity == .calendar { self.openCountdownEvent() } else { self.open() }
        }
    }

    private var screenEdgeClickArea: CGRect? {
        // A notice takes these clicks as well, but a held preview has its own controls.
        guard running, !suspended, !expanded, captureControls == nil, !noticeExpanded,
              !dragPlaceholder, !heldDrag, let panel, panel.isVisible, !panel.ignoresMouseEvents else { return nil }
        let geometry = compactActivityIsVisible ? compactActivityGeometry : self.geometry
        // A notice can be visible even when a menu occupies the simulated cutout.
        guard geometry.isNotched || geometry.compactSideRoom != nil else { return nil }
        var size = surfaceSize
        if geometry.floats { size.width = min(size.width, NotchCapsuleLayout.availableWidth(geometry)) }
        // The menu bar still gets these clicks, so beside a camera a notice
        // leaves the items under its wings alone, as an activity's strip does.
        let area = geometry.activationArea(in: size, hasHeader: peeking,
                                           compactActivity: compactActivityIsVisible || stripNotice != nil)
        guard !area.isEmpty else { return nil }
        let frame = geometry.frame(for: size)
        return CGRect(x: frame.minX + area.minX, y: frame.maxY - area.maxY, width: area.width, height: area.height)
    }

    private func syncScreenEdgeClicks() {
        guard screenEdgeClickArea != nil else { removeScreenEdgeClickMonitors(); return }
        if let original = screenEdgePress?.notice, let shown = stripNotice, original.clickTarget != shown.clickTarget {
            screenEdgePress = nil
        }
        guard screenEdgeClickMonitors.isEmpty else { return }
        // The menu bar owns the first screen row even above its window level.
        // Observe only mouse clicks, with no event tap or Accessibility requirement.
        let events: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp, .leftMouseDragged]
        if let token = NSEvent.addGlobalMonitorForEvents(matching: events, handler: { [weak self] event in
            self?.handleScreenEdgeEvent(event)
        }) { screenEdgeClickMonitors.append(token) }
        if let token = NSEvent.addLocalMonitorForEvents(matching: events, handler: { [weak self] event in
            self?.handleScreenEdgeEvent(event)
            return event
        }) { screenEdgeClickMonitors.append(token) }
    }

    private func handleScreenEdgeEvent(_ event: NSEvent) {
        guard event.type == .leftMouseDown || screenEdgePress != nil else { return }
        guard event.modifierFlags.intersection([.shift, .control, .option, .command, .function]).isEmpty,
              event.clickCount <= 1 else { screenEdgePress = nil; return }
        guard let location = event.cgEvent?.location, let primary = NSScreen.withMenuBar else {
            screenEdgePress = nil
            return
        }
        handleScreenEdgeClick(event.type, at: CGPoint(x: location.x, y: primary.frame.maxY - location.y),
                              isNotchWindow: event.window === panel)
    }

    private func handleScreenEdgeClick(_ type: NSEvent.EventType, at point: CGPoint, isNotchWindow: Bool) {
        guard let area = screenEdgeClickArea else { screenEdgePress = nil; return }
        let local = CGPoint(x: point.x - area.minX, y: area.maxY - point.y)
        switch type {
        case .leftMouseDown:
            screenEdgePress = nil
            // The menu bar a capsule leaves above itself takes its clicks too.
            guard !isNotchWindow, !keepsWorkingSurface,
                  CGRect(x: 0, y: 0, width: area.width, height: 1 + (geometry.floatingGap ?? 0)).contains(local),
                  windowHost?.containsDestination(point) == true,
                  !restingMenuItemOwnsPoint(point) else { return }
            screenEdgePress = (area, point, stripNotice)
            hoverWork?.cancel(); hoverWork = nil
            hoverState.close(pointerInside: true)
        case .leftMouseUp:
            let press = screenEdgePress
            screenEdgePress = nil
            // Keep the original action through expiry. A notice arriving under a
            // resting press still leaves its wings to the menu bar.
            guard let press, !keepsWorkingSurface,
                  !restingMenuItemOwnsPoint(press.point), !restingMenuItemOwnsPoint(point) else { return }
            // A new banner changes even the generic opening to its inbox.
            guard press.notice != nil || stripNotice?.notificationID == nil else { return }
            if geometry.floats, press.notice != nil, notice == nil, point == press.point {
                // The capsule may have shrunk away from a stationary click.
                // The original point was hit-tested and must still be clear of menus.
                let free = CGSize(width: NotchCapsuleLayout.availableWidth(geometry), height: geometry.stripHeight)
                guard geometry.contains(point, in: free) else { return }
            } else {
                guard NotchSupport.screenEdgeArea(area, contains: point)
                        || (stripNotice == nil && NotchSupport.screenEdgeArea(press.area, contains: point)),
                      windowHost?.containsDestination(point) == true else { return }
            }
            if let original = press.notice { activateNotice(original, fromEdgePress: true) }
            else if compactActivity == .calendar { openCountdownEvent() } else { open() }
        case .leftMouseDragged:
            // A press at the screen's edge reports a drag at once, often without
            // moving. Only a drag that leaves the island cancels the click.
            guard !NotchSupport.screenEdgeArea(area, contains: point),
                  !(screenEdgePress.map { NotchSupport.screenEdgeArea($0.area, contains: point) } ?? false) else { return }
            screenEdgePress = nil
        default:
            break
        }
    }

    private func removeScreenEdgeClickMonitors() {
        screenEdgeClickMonitors.forEach(NSEvent.removeMonitor)
        screenEdgeClickMonitors.removeAll()
        screenEdgePress = nil
    }

    private func stopMenuSpaceTimer() {
        menuSpaceTimer?.invalidate()
        menuSpaceTimer = nil
        menuSpaceGeneration += 1
    }

    private func stopStatusItemOverlapMonitoring() {
        statusItemOverlapTimer?.invalidate()
        statusItemOverlapTimer = nil
        // Monitoring can stop while the island is aside for an item — entering
        // full screen, for example. The flag has to stop with it, or a hover
        // opening stays refused with no timer left to clear it.
        resetStatusItemOverlap()
        syncStatusItemPointerMonitoring()
    }

    private func stopMenuSpaceMonitoring() {
        stopMenuSpaceTimer()
        stopStatusItemOverlapMonitoring()
    }

    /// Displays that share Spaces show the menu bar on the main one only.
    private var displayHasMenuBar: Bool {
        NSScreen.screensHaveSeparateSpaces || NSScreen.withMenuBar?.frame == geometry.screen
    }

    private func syncMenuSpaceMonitoring() {
        syncHostedStatusMonitoring()
        guard running, !suspended, !hiddenInFullscreen else { stopMenuSpaceMonitoring(); return }
        // An island floating below the bar never meets its menus, so it is
        // treated like a display without a menu bar.
        let hasBar = displayHasMenuBar && !geometry.floatsBelowMenuBar
        if hasBar, restingMenuSpaceFrame != nil, !hiddenUntilHover, inside || statusItemOverlap {
            startStatusItemOverlapMonitoring()
        } else if !hasBar || restingMenuSpaceFrame == nil || hiddenUntilHover {
            clearStatusItemOverlap()
            stopStatusItemOverlapMonitoring()
        }
        // The cover preference leaves an idle simulated island visible even
        // when AX is slow or unavailable. Only an actual status item under
        // the pointer moves it aside.
        if NotchSupport.coversMenus() || !hasBar {
            stopMenuSpaceTimer()
            applyMenuSpace(NotchMenuBarLayout.sideRoom(screen: geometry.screen, cameraWidth: geometry.cameraWidth,
                                                       barHeight: geometry.menuBarHeight, occupied: []))
            return
        }
        let wanted = (!hiddenUntilHover || NotchSupport.hiddenShowsActivity()) && !expanded && captureControls == nil
            && (idleContent != .none || compactActivity != nil || !geometry.isNotched || mascotWantsRoom)
        guard wanted else { stopMenuSpaceTimer(); return }
        guard AXIsProcessTrusted() else {
            stopMenuSpaceTimer()
            applyMenuSpace(nil)
            return
        }
        guard menuSpaceTimer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.readMenuSpace() }
        timer.tolerance = 0.2
        menuSpaceTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        readMenuSpace()
    }

    private func invalidateMenuSpace() {
        menuSpaceGeneration += 1
        // Keep a settled layout during a brief remeasurement; a slow read withdraws the old clearance.
        readMenuSpace()
    }

    private func screenParametersDidChange() {
        screenEdgePress = nil
        guard running, !suspended else { return }
        screenRefreshWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.screenRefreshWork = nil
            guard self.running, !self.suspended else { return }
            self.invalidateMenuSpace()
            self.syncWithPreferences()
        }
        screenRefreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
    }

    private func readMenuSpace() {
        // The displayed menus belong to the menu bar's owner, which is not the
        // frontmost application while an accessory app such as a launcher has
        // focus; that app's own menu geometry was never laid out. When our own
        // Settings has focus, the menu owner can briefly be nil.
        guard menuSpaceTimer != nil, !menuSpaceReading else { return }
        guard let pid = NSWorkspace.shared.menuBarOwningApplication?.processIdentifier
            ?? (NSApp.isActive ? getpid() : nil) else { applyMenuSpace(nil); return }
        menuSpaceReading = true
        let generation = menuSpaceGeneration
        let geometry = geometry
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? geometry.screen.maxY
        let window = panel?.windowNumber ?? -1
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.menuSpaceTimer != nil, self.menuSpaceReading, self.menuSpaceGeneration == generation else { return }
            self.applyMenuSpace(nil)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30, execute: timeout)
        menuSpaceQueue.async { [weak self] in
            let room = NotchMenuBarSpace.measure(pid: pid, geometry: geometry,
                                                primaryTop: primaryTop, ownWindow: window)
            DispatchQueue.main.async {
                timeout.cancel()
                guard let self else { return }
                self.menuSpaceReading = false
                guard self.menuSpaceTimer != nil else { return }
                guard self.menuSpaceGeneration == generation,
                      (NSWorkspace.shared.menuBarOwningApplication?.processIdentifier
                        ?? (NSApp.isActive ? getpid() : nil)) == pid else {
                    self.readMenuSpace(); return
                }
                self.applyMenuSpace(room)
            }
        }
    }

    private func applyMenuSpace(_ room: CGFloat?) {
        menuSpaceRoom = room
        applyEffectiveMenuSpace(statusItemOverlap ? nil : room)
    }

    private func applyEffectiveMenuSpace(_ room: CGFloat?) {
        guard geometry.compactSideRoom != room else { return }
        let previousSize = surfaceSize
        let grows = (room ?? 0) > (geometry.compactSideRoom ?? 0)
        geometry.compactSideRoom = room
        // Losing a safe center must also hide an unchanged bare cutout.
        if previousSize != surfaceSize || panel?.isVisible != true || room == nil {
            refreshPresentation(animated: grows)
        } else { syncScreenEdgeClicks() }
    }

    // MARK: - Status Item Overlap

    /// The island's clickable footprint while it rests, or nil when it is
    /// open, peeking, or showing something that must not be yanked away.
    private var restingMenuSpaceFrame: CGRect? {
        guard !expanded, !peeking, !showsCompactActivityPicker, notice == nil,
              captureControls == nil, !dragPlaceholder, !fullscreenCompact,
              compactActivity == nil else { return nil }
        // Measure the surface the island is presenting, not the window that
        // carries it: during a transition the window still spans the size it
        // is leaving, and latching that frame would keep the footprint marked
        // as covered long after the item has gone.
        let size = surfaceSize
        guard size.width > 0, size.height > 0 else { return nil }
        return geometry.frame(for: size)
    }

    /// Modern macOS hosts status items behind one menu-bar window. Sampling
    /// just that AX host also gives every passive copy its display's slots.
    private func syncHostedStatusMonitoring() {
        guard #available(macOS 27, *), running, !suspended, AXIsProcessTrusted(), compactActivity == nil,
              (restingMenuSpaceFrame != nil && !hiddenInFullscreen && !hiddenUntilHover && displayHasMenuBar)
                || showsOnAllDisplays && !NotchSupport.hidesUntilHover() else {
            let hadFrames = !hostedStatusFrames.isEmpty
            stopHostedStatusMonitoring()
            if hadFrames {
                updateStatusItemOverlap()
                syncRestingMousePolicy()
                syncMirrors()
            }
            return
        }
        // The same slots can cover a different footprint after closing a
        // notice, restoring wings or moving the live island to a mirror.
        if !hostedStatusFrames.isEmpty { updateStatusItemOverlap() }
        guard hostedStatusTimer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.readHostedStatusItems() }
        timer.tolerance = 0.25
        hostedStatusTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        readHostedStatusItems()
    }

    private func stopHostedStatusMonitoring() {
        if let timer = hostedStatusTimer {
            timer.invalidate()
            hostedStatusTimer = nil
            hostedStatusGeneration += 1
        }
        lastHostedStatusRead = -.infinity
        hostedStatusFrames.removeAll()
    }

    private var hostedMenuBars: [CGDirectDisplayID: CGRect] {
        var bars: [CGDirectDisplayID: CGRect] = [:]
        for screen in NSScreen.screens where screen.notchDisplayID == displayID || showsOnAllDisplays {
            guard NSScreen.screensHaveSeparateSpaces || NSScreen.withMenuBar == screen else { continue }
            let frame = screen.frame
            let height = menuBarMeasurements.height(displayID: screen.notchDisplayID, frame: frame,
                visibleTop: screen.visibleFrame.maxY, scale: screen.backingScaleFactor, statusBarThickness: NSStatusBar.system.thickness)
            bars[screen.notchDisplayID] = CGRect(x: frame.minX, y: frame.maxY - height, width: frame.width, height: height)
        }
        return bars
    }

    private func readHostedStatusItems() {
        guard hostedStatusTimer != nil, !readingHostedStatusItems else { return }
        guard AXIsProcessTrusted() else { syncHostedStatusMonitoring(); return }
        let bars = hostedMenuBars
        guard !bars.isEmpty, let primaryTop = NSScreen.screens.first?.frame.maxY else { applyHostedStatusItems([:]); return }
        // The pointer approaching any menu bar, including a copy's display,
        // can need a fresh slot now. Away from the menus, keep the host quiet.
        let nearMenus = bars.values.contains { $0.insetBy(dx: 0, dy: -8).contains(NSEvent.mouseLocation) }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastHostedStatusRead >= (nearMenus ? 0.25 : 5) else { return }
        lastHostedStatusRead = now
        let generation = hostedStatusGeneration
        readingHostedStatusItems = true
        menuSpaceQueue.async { [weak self] in
            let frames = NotchMenuBarSpace.hostedStatusItems(bars: bars, primaryTop: primaryTop)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.readingHostedStatusItems = false
                guard self.hostedStatusTimer != nil, self.hostedStatusGeneration == generation,
                      self.hostedMenuBars == bars else { return }
                self.applyHostedStatusItems(frames)
            }
        }
    }

    private func applyHostedStatusItems(_ frames: [CGDirectDisplayID: [CGRect]]) {
        guard hostedStatusFrames != frames else { return }
        hostedStatusFrames = frames
        updateStatusItemOverlap()
        syncRestingMousePolicy()
        syncMirrors()
    }

    private func hostedStatusItemOverlaps(_ frame: CGRect, geometry: NotchGeometry, displayID: CGDirectDisplayID) -> Bool {
        NotchMenuBarLayout.statusItemOverlaps(frame, statusItems: hostedStatusFrames[displayID] ?? [],
                                              cutout: geometry.restingCutout)
    }

    private func restingStatusItemCovers(_ point: CGPoint, on displayID: CGDirectDisplayID) -> Bool {
        guard hostedStatusFrames[displayID]?.contains(where: { $0.contains(point) }) == true,
              let screen = NSScreen.screens.first(where: { $0.notchDisplayID == displayID }) else { return false }
        return baseGeometry(for: screen).physicalCamera?.contains(point) != true
    }

    private func startStatusItemOverlapMonitoring() {
        // The pointer has reached the island: from here its moves decide
        // whether an item under the island needs its place.
        defer { syncStatusItemPointerMonitoring() }
        // Only a resting island has a footprint to protect. While it is open,
        // peeking, or showing a notice there is nothing to compare, and a
        // timer started there would never see a frame to clear itself with.
        guard statusItemOverlapTimer == nil, let frame = restingMenuSpaceFrame,
              checkedStatusItemFrame != frame else { return }
        checkedStatusItemFrame = frame
        readHostedStatusItems()
        // Sample once on arrival. Only a confirmed CG item needs further
        // checks, to follow it while the menu manager moves it about.
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.readStatusItemOverlap()
        }
        timer.tolerance = 0.1
        statusItemOverlapTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        readStatusItemOverlap()
    }

    private func readStatusItemOverlap() {
        guard statusItemOverlapTimer != nil else { return }
        guard let live = restingMenuSpaceFrame, displayHasMenuBar, !hiddenUntilHover, !hiddenInFullscreen else {
            clearStatusItemOverlap()
            stopStatusItemOverlapMonitoring()
            return
        }
        if let screen = statusItemOverlapScreen, screen != geometry.screen { resetStatusItemOverlap() }
        cgStatusItems = NotchMenuBarSpace.coveringStatusItems(
            statusItemOverlapHold ?? live, screen: geometry.screen, barHeight: geometry.menuBarHeight,
            primaryTop: NSScreen.screens.first?.frame.maxY ?? geometry.screen.maxY,
            ownWindow: panel?.windowNumber ?? -1, physicalCamera: geometry.physicalCamera,
            cutout: geometry.restingCutout) ?? []
        updateStatusItemOverlap()
        // With the pointer away an item under the island changes nothing, and
        // a bar that stays full would keep this timer running for good.
        if !inside, !statusItemOverlap {
            stopStatusItemOverlapMonitoring()
        } else if cgStatusItems.isEmpty {
            statusItemOverlapTimer?.invalidate()
            statusItemOverlapTimer = nil
        }
    }

    /// The status items lying under `frame`, the island's resting footprint:
    /// the host's slots on modern systems, and the windows the CG check found.
    private func statusItemsCovering(_ frame: CGRect) -> [CGRect] {
        let hosted = displayID.flatMap { hostedStatusFrames[$0] } ?? []
        return NotchMenuBarLayout.coveringStatusItems(frame, statusItems: hosted + cgStatusItems,
                                                      cutout: geometry.restingCutout)
    }

    private func updateStatusItemOverlap() {
        defer { syncStatusItemPointerMonitoring() }
        guard let live = restingMenuSpaceFrame, displayHasMenuBar, !hiddenInFullscreen, !hiddenUntilHover else {
            clearStatusItemOverlap()
            return
        }
        let frame = statusItemOverlapHold ?? live
        // An item under the island takes its place only while the pointer is
        // on it. With the pointer elsewhere the island rests as it is set to,
        // over the menus or in the room they leave.
        let overlapping = NotchMenuBarLayout.yieldsToStatusItem(
            pointer: NSEvent.mouseLocation, footprint: frame, covering: statusItemsCovering(frame),
            cutout: geometry.restingCutout, yielding: statusItemOverlap, pressed: NSEvent.pressedMouseButtons != 0,
            screenTop: geometry.screen.maxY)
        if overlapping, statusItemOverlapHold == nil {
            statusItemOverlapHold = frame
            statusItemOverlapScreen = geometry.screen
        } else if !overlapping {
            statusItemOverlapHold = nil
            statusItemOverlapScreen = nil
        }
        setStatusItemOverlap(overlapping)
    }

    private func syncStatusItemPointerMonitoring() {
        // The flags first: a hidden island hears every move on screen, and
        // its footprint is not worth working out for each one.
        let followingItem = statusItemOverlap || awaitingStatusItemMove
        guard running, !suspended, followingItem || inside,
              let frame = statusItemOverlapHold ?? restingMenuSpaceFrame,
              followingItem || !statusItemsCovering(frame).isEmpty else {
            removeStatusItemPointerMonitors()
            return
        }
        guard statusItemPointerMonitors.isEmpty else { return }
        // A drag can end without another move or any change to the host's slots.
        let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .leftMouseUp, .rightMouseUp, .otherMouseUp]
        let handle: (NSEvent) -> Void = { [weak self] event in
            guard let self else { return }
            if event.type == .mouseMoved || event.type == .leftMouseDragged {
                self.statusItemPointerMoved()
            } else if self.statusItemOverlap {
                // A release can finish an exit, but it isn't a new hover.
                let pendingHover = self.hoverWork
                self.updateStatusItemOverlap()
                guard !self.statusItemOverlap, !self.watchesHiddenHover else { return }
                if self.windowHost?.containsHover(NSEvent.mouseLocation) != true {
                    if self.inside { self.hover(false) }
                } else if self.displayHasMenuBar, self.restingMenuSpaceFrame != nil {
                    // A quick drag can end on a returning wing before the
                    // opening scheduled on entry has reached its deadline.
                    if let pendingHover, self.hoverWork === pendingHover {
                        pendingHover.cancel()
                        self.hoverWork = nil
                    }
                    // An exit during the drag may already have stopped both monitors.
                    self.awaitingStatusItemMove = true
                    self.syncStatusItemPointerMonitoring()
                }
            }
        }
        if let token = NSEvent.addGlobalMonitorForEvents(matching: events, handler: handle) {
            statusItemPointerMonitors.append(token)
        }
        if let token = NSEvent.addLocalMonitorForEvents(matching: events, handler: { event in
            handle(event)
            return event
        }) { statusItemPointerMonitors.append(token) }
    }

    private func removeStatusItemPointerMonitors() {
        awaitingStatusItemMove = false
        statusItemPointerMonitors.forEach(NSEvent.removeMonitor)
        statusItemPointerMonitors.removeAll()
    }

    private func statusItemPointerMoved() {
        let returnedOnRelease = awaitingStatusItemMove
        // A second drag can start before the growing wing takes clicks.
        // Keep checking items, but wait for an unpressed move or an exit.
        awaitingStatusItemMove = returnedOnRelease && NSEvent.pressedMouseButtons != 0
            && windowHost?.containsHover(NSEvent.mouseLocation) == true
        let wasAside = statusItemOverlap
        updateStatusItemOverlap()
        guard !awaitingStatusItemMove, !statusItemOverlap, !watchesHiddenHover else { return }
        // A window ordered out, or back in under the pointer, reports neither
        // an exit nor an entry. Where the pointer is now decides both, so the
        // island that returned opens on hover and these moves stop being read.
        let over = windowHost?.containsHover(NSEvent.mouseLocation) == true
        if over != inside || (over && (wasAside || returnedOnRelease)) { hover(over) }
    }

    private func syncRestingMousePolicy() {
        guard captureControls == nil, let host = windowHost else { return }
        guard restingMenuSpaceFrame != nil, let displayID else {
            host.setMouseEventsIgnored(false)
            return
        }
        // Before macOS 27 each item has a window of its own above the island.
        guard hostedStatusFrames[displayID]?.isEmpty == false else {
            host.setMouseEventsIgnored(false)
            return
        }
        // A hosted item shares the menu bar's background window. Once the
        // island steps aside for the one under the pointer, give it the native
        // click even if a bare physical cutout stays visible. In motion the
        // window still spans the bounds it started from; closing, those of
        // the open island. A pointer already off the island's resting place
        // reaches the items under that frame as well.
        // The refresh that started a motion over an item synced the clicks
        // at the screen edge while the window passed its own on, which ends
        // them. The settled island takes both back.
        let passesClicks = statusItemOverlap || host.isAnimating && !host.containsHover(NSEvent.mouseLocation)
        host.yieldToHostedStatusItems(overlaps: {
            passesClicks && hostedStatusItemOverlaps($0, geometry: geometry, displayID: displayID)
        }, recheck: { [weak self] in
            self?.syncRestingMousePolicy()
            self?.syncScreenEdgeClicks()
        })
    }

    /// The global screen-edge monitor also hears native clicks on other
    /// windows. A resting island leaves such an item and its gesture alone.
    private func restingMenuItemOwnsPoint(_ point: CGPoint) -> Bool {
        guard restingMenuSpaceFrame != nil, let displayID else { return false }
        // At the top screen row, test just inside the bar's half-open frame.
        let barPoint = CGPoint(x: point.x, y: min(point.y, geometry.screen.maxY - 0.5))
        if restingStatusItemCovers(barPoint, on: displayID) { return true }
        return NotchMenuBarSpace.statusItem(at: barPoint, screen: geometry.screen,
            barHeight: geometry.menuBarHeight,
            primaryTop: NSScreen.screens.first?.frame.maxY ?? geometry.screen.maxY,
            ownWindow: panel?.windowNumber ?? -1, physicalCamera: geometry.physicalCamera) != nil
    }

    private func setStatusItemOverlap(_ overlapping: Bool) {
        guard statusItemOverlap != overlapping else { return }
        statusItemOverlap = overlapping
        // The window hands its clicks over only while the island is aside,
        // and not every change of room below refreshes it.
        defer { syncRestingMousePolicy() }
        if overlapping {
            if geometry.compactSideRoom == nil { refreshPresentation(animated: false) }
            else { applyEffectiveMenuSpace(nil) }
            return
        }
        // The pointer left the item, or the item is gone. Keep watching
        // while the pointer still rests on the island: an item can arrive
        // under it before the next menu measurement, and the next click would
        // open the island again. The check can stop once the pointer rests
        // elsewhere too.
        if !inside || restingMenuSpaceFrame == nil {
            stopStatusItemOverlapMonitoring()
        }
        if geometry.compactSideRoom == menuSpaceRoom { refreshPresentation(animated: false) }
        else { applyEffectiveMenuSpace(menuSpaceRoom) }
        // The measurement that ran while the island was aside may describe
        // a bar with no room left. Refresh it now that the island is back.
        readMenuSpace()
    }

    private func resetStatusItemOverlap() {
        let wasAside = statusItemOverlap
        awaitingStatusItemMove = false
        checkedStatusItemFrame = nil
        cgStatusItems = []
        statusItemOverlap = false
        statusItemOverlapHold = nil
        statusItemOverlapScreen = nil
        // The window stops handing its clicks over with the yield, even on a
        // path that brings no refresh after it.
        if wasAside { syncRestingMousePolicy() }
    }

    private func clearStatusItemOverlap() {
        guard statusItemOverlap else { return }
        stopStatusItemOverlapMonitoring()
        applyEffectiveMenuSpace(menuSpaceRoom)
        syncRestingMousePolicy()
    }

    /// Only a laptop reports its lid, and only a laptop can lose its
    /// built-in screen while it keeps running.
    private static let hasLid = BrightnessService.lidClosed() != nil

    private var displayPreference: NotchDisplay {
        NotchDisplay(rawValue: UserDefaults.standard.string(forKey: DefaultsKey.notchDisplay) ?? "") ?? .automatic
    }

    /// The displays as the choice of display reads them: which are built in,
    /// which have a camera housing, and which one has the menu bar.
    private static func displayLayout(_ screens: [NSScreen]) -> (builtIn: [Bool], notched: [Bool], main: Int) {
        (screens.map { CGDisplayIsBuiltin($0.notchDisplayID) != 0 },
         screens.map { $0.safeAreaInsets.top > 0 },
         screens.firstIndex(where: { $0 === NSScreen.withMenuBar }) ?? 0)
    }

    private func screenIndex(in screens: [NSScreen]) -> Int? {
        let preference = displayPreference
        var pointer: Int?
        if preference == .pointer || preference == .all {
            // The island stays on its display until it can follow the pointer.
            let mouse = NSEvent.mouseLocation
            pointer = screens.firstIndex { $0.notchDisplayID == displayID }
                ?? screens.firstIndex { NSMouseInRect(mouse, $0.frame, false) }
        }
        let layout = Self.displayLayout(screens)
        return NotchSupport.screenIndex(preference: preference, builtIn: layout.builtIn, notched: layout.notched,
                                        main: layout.main, pointer: pointer, hasLid: Self.hasLid)
    }

    /// Whether `preference` lets the island reach a connected display without
    /// a notch, so the shape chosen for those displays shows somewhere.
    static func reachesDisplayWithoutNotch(_ preference: NotchDisplay) -> Bool {
        let layout = displayLayout(NSScreen.screens)
        return NotchSupport.reachesDisplayWithoutNotch(preference: preference, builtIn: layout.builtIn,
                                                       notched: layout.notched, main: layout.main, hasLid: hasLid)
    }

    /// With the chosen display away, as the built-in one with the lid closed,
    /// nothing keeps working for an island that cannot show. The Mac is still
    /// in use elsewhere, so a capture preview moves to its own window, and a
    /// finished timer waits to ring until the island can be dismissed again.
    private func withdrawFromMissingScreen() {
        let cancelCapture = captureControlsCancel
        endCaptureControls()
        cancelCapture?()
        let fallback = captureFallback
        clearCapture()
        tearDownPresentation()
        NotchTimerService.shared.suspend()
        // The keys go back to the system while nothing can show them.
        if AppFeature.brightness.isAvailable { BrightnessService.shared.syncWithPreferences() }
        fallback?()
    }

    private func updateScreen() {
        let screens = NSScreen.screens
        menuBarMeasurements.retainDisplays(screens.map(\.notchDisplayID))
        guard let index = screenIndex(in: screens) else { withdrawFromMissingScreen(); return }
        let screen = screens[index]
        displayID = screen.notchDisplayID
        var next = baseGeometry(for: screen)
        let sameMenuBar = next.hasSameMenuBar(as: geometry)
        if sameMenuBar { next.compactSideRoom = geometry.compactSideRoom }
        let access = NotchQuickAccessConfiguration.current()
        next.quickAccessBottomInset = access.hasBottom ? NotchQuickAccessLayout.gutter : 0
        headerShowsSectionsButton = !access.actions.contains(.explore)
        if next != geometry { menuSpaceGeneration += 1; geometry = next }
        // A new camera or bar, such as a notch fit being adjusted, measures the
        // menus again at once rather than leaving the wings off until the timer.
        if !sameMenuBar {
            resetStatusItemOverlap()
            menuSpaceRoom = nil
            updateStatusItemOverlap()
            readMenuSpace()
        }
        if windowHost == nil {
            windowHost = NotchWindowHost(content: AnyView(NotchView(service: self)), geometry: geometry, size: surfaceSize,
                                        background: { AnyView(NotchWindowBackground(presentation: $0)) },
                                        quickAccess: { AnyView(NotchQuickAccessView(service: self, motion: $0, backdrop: $1)) })
            windowHost?.missionControlDidRestore = { [weak self] in self?.missionControlDidRestore() }
            windowHost?.setHoverHandler { [weak self] in self?.hover($0) }
            panel?.title = FeatureStrings.notch(L10n.shared.language).title
        }
        if modules.contains(.files), AppFeature.shelf.isAvailable {
            windowHost?.setFileDropActions(NotchFileDropActions(
                canAccept: { [weak self] pasteboard in
                    self?.canAcceptFileDrop(pasteboard) == true && !ShelfService.shared.isInternalDragActive
                        && ShelfService.shared.canAcceptPasteboard(pasteboard)
                },
                enter: { [weak self] in self?.beginFileDrop($0) },
                accept: { [weak self] in self?.accept($0) == true },
                exit: { [weak self] in
                    guard let self else { return }
                    self.endFileDrop()
                    self.hover(self.windowHost?.contains(NSEvent.mouseLocation) == true)
                },
                update: { [weak self] in self?.updateFileDrop(at: $0) == true }))
        } else { windowHost?.setFileDropActions(nil) }
        panel?.sharingType = NotchSupport.showsInCaptures() ? .readOnly : .none
        updateFullscreenVisibility(displayID: screen.notchDisplayID)
    }

    /// The island's geometry on a display, before its menus are measured.
    private func baseGeometry(for screen: NSScreen) -> NotchGeometry {
        let cameraWidth: CGFloat
        if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            cameraWidth = max(0, right.minX - left.maxX)
        } else { cameraWidth = 0 }
        return NotchGeometry(screen: screen.frame, safeAreaTop: screen.safeAreaInsets.top,
                             cameraWidth: cameraWidth, physicalCameraX: screen.auxiliaryTopLeftArea?.maxX,
                             layout: NotchSize(rawValue: UserDefaults.standard.string(forKey: DefaultsKey.notchSize) ?? "") ?? .spacious,
                             menuBarHeight: menuBarMeasurements.height(
                                displayID: screen.notchDisplayID, frame: screen.frame,
                                visibleTop: screen.visibleFrame.maxY, scale: screen.backingScaleFactor,
                                statusBarThickness: NSStatusBar.system.thickness),
                             customWidth: UserDefaults.standard.double(forKey: DefaultsKey.notchCustomWidth),
                             customHeight: UserDefaults.standard.double(forKey: DefaultsKey.notchCustomHeight),
                             cameraFit: NotchCameraFit.current(), silhouette: NotchSilhouette.current(),
                             capsuleFit: NotchCapsuleFit.current(),
                             hideMenuBarGap: UserDefaults.standard.bool(forKey: DefaultsKey.notchHideMenuBarGap),
                             outline: UserDefaults.standard.bool(forKey: DefaultsKey.notchOutlineEnabled),
                             barEdge: 1 / max(1, screen.backingScaleFactor))
    }

    private func updateFullscreenVisibility(displayID: CGDirectDisplayID) {
        // A game's own full screen leaves the desktop Space in place, so the
        // frontmost app's windows are read when the Space is not full screen.
        let enabled = UserDefaults.standard.bool(forKey: DefaultsKey.notchHideInFullscreen)
        let bySpace = enabled
            && SpaceWindowBridge.topology()?.isFullscreen(on: displayID, separateSpaces: NSScreen.screensHaveSeparateSpaces) == true
        let hidden = bySpace || (enabled && NotchAppFullscreen.coveredDisplays().contains(displayID))
        hiddenByFullscreenSpace = bySpace
        guard hidden != hiddenInFullscreen else { return }
        hiddenInFullscreen = hidden
        if hidden {
            hoverWork?.cancel(); hoverWork = nil
            hoverEmphasized = false
            heldDrag = false
            dragPlaceholder = false
            cancelCaptureControls()
            noticeWork?.cancel(); noticeWork = nil
            endDeparture()
            notice = nil
            noticeExpanded = false
            collapse()
        }
        // Space changes do not run a full preference sync. Restore volume
        // and brightness key routing when the island becomes eligible for
        // feedback again, and hand the keys back while it is away.
        if AppFeature.brightness.isAvailable { BrightnessService.shared.syncWithPreferences() }
    }

    private func fullscreenEnvironmentDidChange() {
        // Only the opt-in option depends on Spaces and the active app.
        guard running, !suspended,
              hiddenInFullscreen || UserDefaults.standard.bool(forKey: DefaultsKey.notchHideInFullscreen)
        else { return }
        let wasHidden = hiddenInFullscreen
        let wasBySpace = hiddenByFullscreenSpace
        updateScreen()
        // Each copy follows full screen on its own display.
        updateFullscreenDisplays()
        syncMirrors()
        // An unchanged state must not cut short a transition on screen, such
        // as the island closing after a click in another app.
        guard hiddenInFullscreen != wasHidden else { return }
        syncVisibleConsumers()
        // A full-screen Space already slides the screen, so the island hides and
        // returns at once there. An app's own full screen changes nothing else
        // on screen, so the island eases away and back as it does at any hide.
        let bySpace = wasBySpace || hiddenByFullscreenSpace
        revealingFromAppFullscreen = !bySpace && !hiddenInFullscreen
        refreshPresentation(animated: !bySpace)
        revealingFromAppFullscreen = false
    }

    /// A game can enter or leave its own full screen while it stays
    /// frontmost, with no Space or app change to announce it. A light poll
    /// follows that only while the island hides in full screen.
    private func syncAppFullscreenMonitoring() {
        guard running, !suspended, UserDefaults.standard.bool(forKey: DefaultsKey.notchHideInFullscreen) else {
            stopAppFullscreenMonitoring()
            return
        }
        appFullscreenDisplays = NotchAppFullscreen.coveredDisplays()
        guard appFullscreenTimer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.readAppFullscreen() }
        timer.tolerance = 0.3
        appFullscreenTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopAppFullscreenMonitoring() {
        appFullscreenTimer?.invalidate()
        appFullscreenTimer = nil
        appFullscreenDisplays = []
    }

    /// Only a change reevaluates the island, so a steady game costs one
    /// window list read per second, off the main thread.
    private func readAppFullscreen() {
        NotchAppFullscreen.checkCoveredDisplays { [weak self] covered in
            guard let self, self.appFullscreenTimer != nil, covered != self.appFullscreenDisplays else { return }
            self.appFullscreenDisplays = covered
            self.fullscreenEnvironmentDidChange()
        }
    }

    private func installObservers() {
        observe(.default, NSMenu.didBeginTrackingNotification) { [weak self] in
            guard let self else { return }
            self.activityPickerMenuOpen = self.showsCompactActivityPicker
            self.trackingMenu = true
            self.hoverWork?.cancel()
        }
        observe(.default, NSMenu.didEndTrackingNotification) { [weak self] in
            guard let self else { return }
            self.trackingMenu = false
            self.activityPickerMenuOpen = false
            self.hover(self.windowHost?.contains(NSEvent.mouseLocation) == true)
            self.refreshPresentation()
        }
        observe(.default, NSApplication.didChangeScreenParametersNotification) { [weak self] in
            self?.screenParametersDidChange()
        }
        observers.append((.default, DefaultsChangeObserver.observe { [weak self] in
            self?.schedulePreferenceSync()
        }))
        observe(.default, .menuPanelWillShow) { [weak self] in self?.collapse() }
        observe(.default, .shelfAirDropDidFinish) { [weak self] in self?.airDropDidFinish() }
        observe(.default, NSWindow.didBecomeKeyNotification) { [weak self] in self?.syncPanelKey() }
        observe(.default, NSWindow.didResignKeyNotification) { [weak self] in self?.syncPanelKey() }
        session.onConsole = SessionActivity.shared.isActive
        session.locked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.accessibilityDisplayOptionsDidChangeNotification) { [weak self] in
            self?.schedulePreferenceSync()
        }
        observe(workspace, NSWorkspace.activeSpaceDidChangeNotification) { [weak self] in
            self?.screenEdgePress = nil
            self?.fullscreenEnvironmentDidChange()
        }
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observe(workspace, name) { [weak self] in
                guard let self, self.menuSpaceTimer != nil else { return }
                self.applyMenuSpace(nil)
                self.invalidateMenuSpace()
            }
        }
        observe(workspace, NSWorkspace.didActivateApplicationNotification) { [weak self] in self?.applicationDidActivate() }
        observe(workspace, NSWorkspace.willSleepNotification) { [weak self] in
            self?.updateSession { $0.sleeping = true }
        }
        observe(workspace, NSWorkspace.didWakeNotification) { [weak self] in
            // Sleep ends a screen saver even when its stop goes unannounced.
            self?.updateSession { $0.sleeping = false; $0.screenSaverRunning = false }
        }
        observe(workspace, NSWorkspace.screensDidSleepNotification) { [weak self] in
            self?.updateSession { $0.displaysSleeping = true }
        }
        observe(workspace, NSWorkspace.screensDidWakeNotification) { [weak self] in
            self?.updateSession { $0.displaysSleeping = false }
        }
        observe(workspace, NSWorkspace.sessionDidResignActiveNotification) { [weak self] in
            self?.updateSession { $0.onConsole = false }
        }
        observe(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { [weak self] in
            self?.updateSession { $0.onConsole = true }
        }
        let distributed = DistributedNotificationCenter.default()
        // loginwindow announces a logout, restart or shutdown when it is
        // confirmed, seconds before the other apps have quit and this one is
        // told. The menu bar starts to leave at that first moment.
        for name in ["com.apple.logoutInitiated", "com.apple.restartInitiated", "com.apple.shutdownInitiated"] {
            observe(distributed, Notification.Name(name)) { [weak self] in self?.hideForPowerOff() }
        }
        observe(workspace, NSWorkspace.willPowerOffNotification) { [weak self] in self?.hideForPowerOff() }
        observe(distributed, Notification.Name("com.apple.logoutCancelled")) { [weak self] in
            self?.returnFromPowerOff()
        }
        observe(distributed, Notification.Name("com.apple.screenIsLocked")) { [weak self] in
            self?.updateSession { $0.locked = true }
        }
        observe(distributed, Notification.Name("com.apple.screenIsUnlocked")) { [weak self] in
            // No screen saver outlasts an unlock, whether or not its stop was announced.
            self?.updateSession { $0.locked = false; $0.screenSaverRunning = false }
            // It slept through the lock and wakes up glad to see you.
            self?.reactMascot(.wakeUp)
        }
        observe(distributed, Notification.Name("com.apple.screensaver.didstart")) { [weak self] in
            self?.updateSession { $0.screenSaverRunning = true }
        }
        observe(distributed, Notification.Name("com.apple.screensaver.didstop")) { [weak self] in
            self?.updateSession { $0.screenSaverRunning = false }
        }
    }

    /// AppStorage can notify during drawing. A preference import or a group
    /// of edits only needs one deferred pass over the final saved settings.
    private func schedulePreferenceSync() {
        guard running, preferenceSyncWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.preferenceSyncWork = nil
            guard self.running else { return }
            self.syncWithPreferences()
        }
        preferenceSyncWork = work
        DispatchQueue.main.async(execute: work)
    }

    private func applicationDidActivate() {
        guard !suspended else { return }
        fullscreenEnvironmentDidChange()
        invalidateMenuSpace()
        let identifier = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        guard identifier != Bundle.main.bundleIdentifier, identifier != AssistiveKeyboard.bundleID else { return }
        panel?.resignKey()
        if expanded, modules.contains(.clipboard) { ClipboardHistoryService.shared.rememberPasteTarget() }
        if expanded, !pinned, !keepsWorkingSurface, captureControls == nil,
           NotchSupport.closesOnActivation(openedByHover: openedByHover, clicked: clickedSinceOpening,
                                           pointerInside: windowHost?.containsHover(NSEvent.mouseLocation) == true) {
            collapse()
        }
    }

    private func syncPanelKey() {
        let isKey = panel?.isKeyWindow == true
        if panelIsKey != isKey { panelIsKey = isKey }
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name,
                         action: @escaping () -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in action() }
        observers.append((center, token))
    }

    /// The island leaves before macOS takes the menu bar away.
    private func hideForPowerOff() {
        // Off screen first: the teardown takes a moment, with it still drawn.
        panel?.orderOut(nil)
        updateSession { $0.poweringOff = true }
        // An app that refuses to quit can cancel the shutdown without any
        // announcement, so the island also comes back by itself after a while.
        powerOffRecovery?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.returnFromPowerOff() }
        powerOffRecovery = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: work)
    }

    private func returnFromPowerOff() {
        powerOffRecovery?.cancel(); powerOffRecovery = nil
        updateSession { $0.poweringOff = false }
    }

    private func updateSession(_ change: (inout NotchSessionState) -> Void) {
        guard running else { return }
        let couldPresent = session.canPresent
        let timerCouldRun = session.canRunTimer
        let wasLocked = session.locked
        change(&session)
        // An unlock is someone at the Mac, even when the display's wake is
        // announced after it.
        if session.locked != wasLocked, session.locked ? session.hearsLockChange : session.onConsole,
           NotchLockScreenSupport.playsSounds() {
            NotchLockScreenService.shared.playSound(locking: session.locked)
        }
        // The lock screen starts leaving before the island comes back, since
        // rebuilding the island holds the main thread for a moment. It stops
        // none of the sources an island that returns takes back.
        if wasLocked, !session.locked { NotchLockScreenService.shared.sync(session) }
        if couldPresent != session.canPresent {
            if session.canPresent {
                syncWithPreferences()
            } else {
                let cancel = captureControlsCancel
                endCaptureControls()
                cancel?()
                captureClose?()
                clearCapture()
                tearDownPresentation()
                // The keys go back to the system while nothing can show them.
                if AppFeature.brightness.isAvailable { BrightnessService.shared.syncWithPreferences() }
            }
        }
        // After the island's own teardown or return: what the lock screen
        // starts is not stopped under it, and what the island takes back is
        // not stopped as the lock screen leaves.
        NotchLockScreenService.shared.sync(session)
        // A dark display does not stop an alarm while the same user and Mac
        // remain awake. Privacy changes still apply when presentation is
        // already suspended by the display.
        guard timerCouldRun != session.canRunTimer, !session.canPresent else { return }
        if session.canRunTimer { NotchTimerService.shared.syncWithPreferences() }
        else { NotchTimerService.shared.suspend() }
    }

    /// Event monitors call back on the main thread, where the app delegate
    /// lives, so reading the status item from them is safe.
    private static func pointIsOverStatusItem(_ point: NSPoint) -> Bool {
        MainActor.assumeIsolated {
            (NSApp.delegate as? AppDelegate)?.isOverStatusItem(point) == true
        }
    }

    private func installEventMonitors() {
        guard eventMonitors.isEmpty else { return }
        clickedSinceOpening = false
        typedSinceOpening = false
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let token = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: { [weak self] _ in
            self?.clickedElsewhere()
        }) { eventMonitors.append(token) }
        if let token = NSEvent.addLocalMonitorForEvents(matching: clicks.union(.keyDown), handler: { [weak self] event in
            guard let self else { return event }
            // Escape steps back or closes; any other key into a field is typing.
            if event.type == .keyDown, event.window === self.panel, event.keyCode != 53, self.editingText {
                self.typedSinceOpening = true
            }
            // Opening by pointer may assign a control focus automatically.
            // Restore its visible indicator before handling any keyboard input.
            if event.type == .keyDown, event.window === self.panel, !self.showsKeyboardFocus {
                self.showsKeyboardFocus = true
            }
            // While an input method is composing, Esc belongs to it and
            // drops the candidate; the island takes the next one.
            if event.type == .keyDown, event.window === self.panel, event.keyCode == 53,
               (self.panel?.firstResponder as? NSTextView)?.hasMarkedText() == true { return event }
            // The Command Bar inside the island reads its own keys, Escape included.
            if event.type == .keyDown, event.window === self.panel, self.showingCommandBar { return event }
            if event.type == .keyDown, event.window === self.panel, self.captureControls == nil {
                let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
                if modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "k" {
                    self.toggleSections()
                    return nil
                }
                if modifiers == [.command, .option],
                   let module = NotchSupport.moduleShortcut(event.charactersIgnoringModifiers ?? "", modules: self.modules) {
                    self.select(module)
                    return nil
                }
                if event.keyCode == 48, modifiers == .control || modifiers == [.control, .shift],
                   let module = NotchSupport.adjacentModule(to: self.selected, modules: self.modules,
                                                           backwards: modifiers.contains(.shift)) {
                    self.select(module)
                    return nil
                }
                if event.keyCode == 53, self.showingSections {
                    self.toggleSections()
                    return nil
                }
                if self.handleSectionKey(event) { return nil }
                if self.handleScratchpadKey(event) { return nil }
                if self.handleClipboardPasteKey(event) { return nil }
            }
            if event.type == .keyDown, event.window === self.panel, self.selected == .tools, !self.showingAppPanel, !self.showingSections {
                let launcher = QuickLauncherService.shared
                // The rail reads across its rows until it scrolls, in the
                // rows the open page leaves it below its header; the editing
                // grid keeps its own rows.
                let flow: QuickToolsSupport.GridFlow = launcher.isEditing
                    ? .rows(columns: NotchSupport.toolColumns)
                    : self.expandedGeometry.toolFlow(count: launcher.visibleItems.count)
                return launcher.handlePanelKey(event, flow: flow)
            }
            if event.type == .keyDown, event.window === self.panel, event.keyCode == 53 {
                // A level or timer duration being typed cancels on Escape by
                // itself, and the scratchpad's find bar closes on it; the
                // next one steps back.
                if let editor = self.panel?.firstResponder as? NSTextView, editor.isFieldEditor,
                   ((editor.delegate as AnyObject?) is MixerPercentNativeTextField
                    || (editor.delegate as AnyObject?) is NotchTimerNumberNativeField) { return event }
                if PlainTextEditor.findBarHasKeyboard(in: self.panel) { return event }
                self.stepBack()
                return nil
            }
            let click = clicks.contains(NSEvent.EventTypeMask(rawValue: 1 << event.type.rawValue))
            let islandWindow = self.ownsWindow(event.window)
            if click, islandWindow { self.clickedSinceOpening = true }
            if click, !islandWindow { self.clickedElsewhere() }
            return event
        }) { eventMonitors.append(token) }
    }

    /// The island stayed open for AirDrop's window; once it has sent or was
    /// cancelled, the island closes with it.
    private func airDropDidFinish() {
        guard expanded, !showingSections, selected == .files, !ShelfSharePresenter.isSending else { return }
        collapse()
    }

    /// A screenshot preview closes through its controller, which keeps it
    /// while a share link is still being made.
    private func clickedElsewhere() {
        guard !keepsSurfaceOnClick,
              windowHost?.contains(NSEvent.mouseLocation) != true,
              !mirrors.values.contains(where: { $0.model.shown && $0.host.contains(NSEvent.mouseLocation) }),
              !Self.pointIsOverStatusItem(NSEvent.mouseLocation),
              !AssistiveKeyboard.ownsCocoaPoint(NSEvent.mouseLocation) else { return }
        if showsCapturePreview { captureDismiss?() } else { collapse() }
    }

    /// The panel and what hangs from it: a SwiftUI popover opened in the
    /// island is a child window, so a click in it is not a click away.
    private func ownsWindow(_ window: NSWindow?) -> Bool {
        guard let window, let panel else { return false }
        return sequence(first: window, next: { $0.parent }).contains { $0 === panel }
    }

    private func pointerOverChildWindow(_ point: CGPoint) -> Bool {
        panel?.childWindows?.contains { $0.isVisible && $0.frame.contains(point) } == true
    }

    private func syncGestures() {
        if !NotchGestureSupport.isEnabled() { resetGesture() }
        panel?.handleScroll = { [weak self] event in self?.handleScroll(event) ?? false }
    }

    /// The gallery steps its rows from the wheel; every other scroll over the
    /// island is a gesture candidate.
    private func handleScroll(_ event: NSEvent) -> Bool {
        handleSectionScroll(event) || handleGesture(event)
    }

    private func handleSectionScroll(_ event: NSEvent) -> Bool {
        guard running, !suspended, expanded, showingSections, let panel, !trackingMenu,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else {
            sectionScroll = NotchSectionScroll()
            return false
        }
        let screenPoint = panel.convertPoint(toScreen: event.locationInWindow)
        // The header keeps its own gesture; the tiles and the rest of the body step rows.
        guard windowHost?.containsSurface(screenPoint) == true,
              panel.frame.maxY - screenPoint.y > expandedGeometry.headerTopInset + expandedGeometry.headerRowHeight else {
            sectionScroll = NotchSectionScroll()
            return false
        }
        let steps = sectionScroll.steps(deltaY: Double(event.scrollingDeltaY), timestamp: event.timestamp,
                                        precise: event.hasPreciseScrollingDeltas, hasPhase: !event.phase.isEmpty,
                                        began: event.phase.contains(.began),
                                        ended: !event.phase.intersection([.ended, .cancelled]).isEmpty,
                                        momentum: !event.momentumPhase.isEmpty)
        if steps != 0 { scrollSections(by: steps) }
        return true
    }

    /// Forgets the scroll sequence; an island following it goes back to rest.
    private func resetGesture() {
        gesture = NotchGestureSupport()
        pullWatchdog?.cancel(); pullWatchdog = nil
        windowHost?.releasePull()
    }

    private func handleGesture(_ event: NSEvent) -> Bool {
        let handled = followGesture(event)
        // Whatever ended the pull without opening or closing, the island
        // goes back; an opening or closing has already taken its shape.
        if !gesture.isPulling { windowHost?.releasePull() }
        return handled
    }

    private func followGesture(_ event: NSEvent) -> Bool {
        guard running, !suspended, NotchGestureSupport.isEnabled(), let panel,
              !trackingMenu, captureControls == nil, !heldDrag,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else {
            resetGesture()
            return false
        }
        let screenPoint = panel.convertPoint(toScreen: event.locationInWindow)
        guard windowHost?.contains(screenPoint) == true else { resetGesture(); return false }
        let fromTop = panel.frame.maxY - screenPoint.y
        let inHeader = NotchSupport.gestureIsOverHeader(expanded: expanded, peeking: peeking,
                                                       fromTop: fromTop, safeTop: expanded ? expandedGeometry.headerTopInset : geometry.safeContentTop,
                                                       height: expanded ? expandedGeometry.headerRowHeight : NotchLayout.headerHeight)
        let interaction = NotchGestureSupport.nativeInteraction(at: panel.contentView?.hitTest(event.locationInWindow))
        let musicSurface = modules.contains(.music)
            && (compactMusicIsVisible || noticeIsTrackInfo
                || (expanded && selected == .music && !showingAppPanel && !showingSections && !showingCommandBar))
        let vertical = NotchGestureSupport.allowsVertical(expanded: expanded, inHeader: inHeader,
                                                          musicSurface: musicSurface,
                                                          control: interaction.control, scroll: interaction.scroll)
        // Over another closed activity, a sideways swipe steps through the
        // activities the picker offers, as choosing the next one there.
        let activitySurface = !musicSurface && compactActivityIsVisible && compactActivities.count > 1
        // An open page with neighbours swipes sideways to them, as Spaces do,
        // from its top row or anywhere on a page that is not the player.
        let panelSurface = expanded && !peeking && modules.count > 1 && !showingAppPanel && selectedMetric == nil
            && !showingSections && !showingCommandBar
        let panels = panelSurface && (inHeader || !musicSurface)
        let horizontal = !interaction.control && !interaction.scroll
            && (panels || (!inHeader && (musicSurface || activitySurface)))
        let dismissible = notice != nil && !expanded && !peeking
        // Only a trackpad, which reports where the fingers are, is followed;
        // a wheel opens and closes in steps, and so does Reduce Motion. An
        // opening or closing a pull committed to finishes before another starts.
        let pull = event.hasPreciseScrollingDeltas && !event.phase.isEmpty
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let x = NotchGestureSupport.movement(Double(event.scrollingDeltaX), precise: event.hasPreciseScrollingDeltas,
                                             inverted: event.isDirectionInvertedFromDevice)
        let y = NotchGestureSupport.movement(Double(event.scrollingDeltaY), precise: event.hasPreciseScrollingDeltas,
                                             inverted: event.isDirectionInvertedFromDevice)
        guard let action = gesture.handle(x: x, y: y, timestamp: event.timestamp,
                                          began: event.phase.contains(.began),
                                          ended: !event.phase.intersection([.ended, .cancelled]).isEmpty,
                                          momentum: !event.momentumPhase.isEmpty,
                                          precise: event.hasPreciseScrollingDeltas,
                                          hasPhase: !event.phase.isEmpty,
                                          allowVertical: vertical && !pullCommit.isSettling,
                                          allowHorizontal: horizontal, expanded: expanded,
                                          dismissible: dismissible, pull: pull,
                                          cancelled: event.phase.contains(.cancelled)) else { return false }
        switch action {
        case .pull(let displacement):
            // The island changed under the fingers, as when hovering opened
            // it: it no longer follows them, and lifting decides as before.
            guard displacement == 0 || (displacement > 0) != expanded else { return true }
            windowHost?.pull(CGFloat(displacement))
            watchPull()
        case .retract:
            windowHost?.releasePull()
        case .open, .close:
            let pulled = windowHost?.isPulled == true
            if action == .open { open() } else { collapse() }
            if pulled { settleCommit() }
        case .dismiss:
            guard notice != nil, !expanded else { resetGesture(); return false }
            dismissNotice()
            provideHapticFeedback()
        case .forward, .back:
            if panels {
                // Fingers moving left bring in what lies to the right, as Spaces do.
                // Changing the page taps on its own.
                stepPanel(backwards: action == .back)
                return true
            }
            if musicSurface {
                NowPlayingService.shared.skipFromGesture(forward: action == .forward)
            } else if activitySurface {
                stepCompactActivity(forward: action == .forward)
            } else {
                resetGesture(); return false
            }
            // Opening taps on its own; a skip or a step has nothing else to feel.
            provideHapticFeedback()
        }
        return true
    }

    /// Until the island settles into what a pull committed to, no new pull
    /// starts over it. The token keeps an earlier commit's late report from
    /// ending a newer one.
    private func settleCommit() {
        guard let windowHost else { return }
        let token = pullCommit.begin()
        windowHost.whenSettled { [weak self] in self?.pullCommit.finish(token) }
        // A motion cut short by another can settle late; gestures never stay blocked.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.pullCommit.finish(token) }
    }

    /// A pull whose fingers never report lifting, as when the sequence goes
    /// to another window, must not leave the island stretched.
    private func watchPull() {
        pullWatchdog?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.gesture.isPulling else { return }
            self.resetGesture()
        }
        pullWatchdog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    /// The shade behind the open island, while it is open on screen.
    private func syncBlurBackdrop() {
        let visible = running && !suspended && expanded && !fullscreenCompact && !hiddenUntilHover
            && panel?.isVisible == true && NotchBlurBackdrop.isEnabled()
        let bottom = expandedGeometry.forPresentation(expanded: true).floatingDrop + surfaceSize.height
        blurBackdrop.update(visible: visible, screen: geometry.screen, islandBottom: bottom, above: panel)
    }

    /// The next or previous closed activity, wrapping at either end.
    private func stepCompactActivity(forward: Bool) {
        let activities = compactActivities
        guard activities.count > 1, let current = compactActivity,
              let index = activities.firstIndex(of: current) else { return }
        let next = (index + (forward ? 1 : activities.count - 1)) % activities.count
        selectCompactActivity(activities[next])
    }

    /// Spaces stop at the first and last desktop; the swipe does too, and the
    /// keyboard's Control-Tab keeps the wrapping cycle.
    private func stepPanel(backwards: Bool) {
        guard let next = NotchSupport.steppedItem(from: selected, in: modules, backwards: backwards),
              next != selected else {
            windowHost?.bumpContent(forward: !backwards)
            return
        }
        open(next, takeFocus: nil)
    }

    /// One open page giving way to another slides along the page order;
    /// anything else entering or leaving, such as a detail or the gallery, fades.
    private func pageSlide(to destination: NotchModule, appPanel: Bool, metric: MetricDetailKind?,
                           sections: Bool) -> NotchContentTransition {
        guard destination != selected, !showingCommandBar, !showingAppPanel, !appPanel, selectedMetric == nil,
              metric == nil, !showingSections, !sections,
              let from = modules.firstIndex(of: selected), let to = modules.firstIndex(of: destination) else {
            return .replace
        }
        return to > from ? .slideNext : .slidePrevious
    }

    private func removeEventMonitors() {
        eventMonitors.forEach(NSEvent.removeMonitor)
        eventMonitors.removeAll()
    }

    @MainActor
    func showUpdate() {
        guard running, !suspended, expanded, case .available = UpdateService.shared.state else { return }
        collapse()
        appDelegate()?.showUpdatePreview()
    }

    private func bindEvents() {
        subscriptions.removeAll()
        if let token = ownSwitchObserver {
            InputSourceBorrow.stopObservingSwitches(token)
            ownSwitchObserver = nil
        }
        if modules.contains(.timer) {
            NotchTimerService.shared.$session.removeDuplicates().receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.syncMenuSpaceMonitoring()
                    self?.objectWillChange.send()
                    self?.refreshPresentation()
                }.store(in: &subscriptions)
        }
        if modules.contains(.watch) {
            // The strip resizes with its reading, and when the area turns
            // out to hold only a picture.
            let watch = NotchWatchService.shared
            Publishers.CombineLatest3(watch.$state.removeDuplicates(), watch.$headline.removeDuplicates(),
                                      watch.$preview.map { $0 != nil }.removeDuplicates())
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.syncMenuSpaceMonitoring()
                    self?.objectWillChange.send()
                    self?.refreshPresentation()
                }.store(in: &subscriptions)
        }
        if modules.contains(.music) {
            let music = NowPlayingService.shared
            music.$playback.combineLatest(music.$artworkImage, music.$artworkTint)
                .sink { [weak self] playback, artwork, tint in
                    // @Published sends before storing the new value. Keep the last
                    // visible track and cover before playback disappears.
                    guard playback != nil else { return }
                    self?.rememberPresentedMusic(playback: playback, artwork: artwork, tint: tint)
                }.store(in: &subscriptions)
            // Received at once, before the reading that ends the song is
            // published, so the strip leaves as its own song, cover included.
            music.trackEnds
                .sink { [weak self] in self?.holdEndingTrack() }
                .store(in: &subscriptions)
            music.$playback.map { ($0 != nil, $0?.isPlaying == true) }
                .removeDuplicates { $0 == $1 }.receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.syncMenuSpaceMonitoring()
                    self?.objectWillChange.send()
                    self?.refreshPresentation()
                }.store(in: &subscriptions)
            // A strip naming its song fits the next song's name in place, or
            // its cover and bars when the next reading names nothing.
            music.$playback.map { [$0?.track.title, $0?.track.artist] }.removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.fitNamedMusicStrip() }
                .store(in: &subscriptions)
            // The strip's button shows what a click asked for until the player
            // says the same, or moves on to another song.
            music.$playback.map { $0?.isPlaying }.removeDuplicates().receive(on: DispatchQueue.main)
                .sink { [weak self] playing in
                    if let self, self.musicStripRequest == playing { self.endMusicStripRequest() }
                }.store(in: &subscriptions)
            // Received once the reading of the song or player taking over is
            // stored, so the island refreshes for that one.
            music.$playback.removeDuplicates(by: NowPlayingPlayback.sameRecording).receive(on: DispatchQueue.main)
                .sink { [weak self] playback in self?.endMusicStripSong(playback) }
                .store(in: &subscriptions)
            // Music starting, not music already playing when the island came up.
            music.$playback.map { $0?.isPlaying == true }
                .removeDuplicates().dropFirst().filter { $0 }.receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.mascotHearsMusic() }
                .store(in: &subscriptions)
            // A capsule names each new song for a moment: the song playing,
            // or the next one once the notice releases the song it held.
            music.$playback.map { $0?.track.title }.removeDuplicates().map { _ in () }
                .merge(with: $heldMusic.map { $0?.playback.track.title }.removeDuplicates().map { _ in () })
                .receive(on: DispatchQueue.main)
                .sink { [weak self] in self?.nameCapsuleSong() }
                .store(in: &subscriptions)
            // Pausing names the song where the visualizer was, and playing
            // gives the bars back, so the capsule fits either.
            music.$playback.map { $0?.isPlaying == true }.removeDuplicates().dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refreshCapsuleMusic() }
                .store(in: &subscriptions)
        }
        if NotchSupport.routes(.track) {
            // Received at once, on the main thread, while the strip still
            // shows the previous song.
            NowPlayingService.shared.trackChanges
                .sink { [weak self] in self?.scheduleTrackNotice() }
                .store(in: &subscriptions)
        }
        if modules.contains(.tools) {
            // The tools page is a rail sized by its tiles; editing or a
            // hosted utility turns it into a page.
            let launcher = QuickLauncherService.shared
            launcher.$isEditing.map { _ in () }
                .merge(with: launcher.$activeUtility.map { _ in () }, launcher.$hiddenItemsRaw.map { _ in () })
                .dropFirst(3).receive(on: DispatchQueue.main)
                .sink { [weak self] in
                    guard let self, self.expanded, self.selected == .tools, !self.showingAppPanel, !self.showingSections else { return }
                    self.refreshPresentation()
                }.store(in: &subscriptions)
        }
        if NotchSupport.routes(.download) {
            NotchDownloadService.shared.$items.receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.syncMenuSpaceMonitoring()
                self?.objectWillChange.send()
                self?.refreshPresentation()
            }.store(in: &subscriptions)
            NotchDownloadService.shared.onArrival = { [weak self] item in
                self?.show(NotchNotice(event: .download,
                    title: FeatureStrings.notchFiles(L10n.shared.language).completed,
                    detail: item.name, symbol: "arrow.down.circle.fill", mascot: .celebrate))
                self?.reactMascot(.celebrate)
            }
            NotchDownloadService.shared.onFailure = { [weak self] in self?.reactMascot(.confused) }
        }
        if modules.contains(.agents) {
            // Only what changes the island's size or strip: a turn starting or
            // ending, the first read landing, which agents have cards, and
            // which are working, since each one's mark widens the strip.
            AgentUsageService.shared.$snapshot
                .map { ($0.loaded, $0.live.isEmpty, $0.seen, $0.cursorProjectsFound, Set($0.live.map(\.provider))) }
                .removeDuplicates(by: ==)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.syncMenuSpaceMonitoring()
                    self?.objectWillChange.send()
                    self?.refreshPresentation()
                }.store(in: &subscriptions)
            // An added or removed Codex account adds or removes a card.
            CodexProfileLimitsService.shared.$states
                .map { $0.map(\.id) }
                .removeDuplicates()
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    guard let self, self.selected == .agents else { return }
                    self.objectWillChange.send()
                    self.refreshPresentation()
                }.store(in: &subscriptions)
        }
        if modules.contains(.calendar) {
            NotchCalendarService.shared.$countdown.removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.syncMascotCalendar()
                    self?.syncMenuSpaceMonitoring()
                    self?.objectWillChange.send()
                    self?.refreshPresentation()
                }.store(in: &subscriptions)
        }
        // The companion is wide awake while Keep Awake holds the Mac up, and
        // yawns as it lets go.
        KeepAwakeManager.shared.$isActive.removeDuplicates().dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncMascotKeepAwake() }
            .store(in: &subscriptions)
        if NotchKeepAwakeSupport.showsActivity() {
            // A session starting or ending, or its end moving, which can
            // change the reading and the wings it needs.
            let awake = KeepAwakeManager.shared
            awake.$isActive.combineLatest(awake.$endDate).removeDuplicates { $0 == $1 }
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.syncMenuSpaceMonitoring()
                    self?.objectWillChange.send()
                    self?.refreshPresentation()
                }.store(in: &subscriptions)
        }
        if NotchSupport.routes(.agents) {
            AgentUsageService.shared.events.receive(on: DispatchQueue.main)
                .sink { [weak self] in self?.showAgentEvent($0) }
                .store(in: &subscriptions)
        }
        stopPower()
        if NotchSupport.routes(.volume) {
            bindVolumeEvents()
        }
        if NotchSupport.routes(.inputSource) {
            // The layout labels already refresh on every source change and
            // post when they do, including once at launch; the current source
            // is read now so that first post announces nothing.
            ownInputSourceID = nil
            inputSourceID = InputSourceSelection.currentReading()?.id
            // The Command Bar borrows a layout while it is up, and both of
            // its switches are the app's own. The borrow reports them here
            // through the neutral channel instead of reaching for this
            // service, which may not be installed at all.
            ownSwitchObserver = InputSourceBorrow.observeSwitches { [weak self] sourceID in
                self?.noteOwnInputSourceSwitch(to: sourceID)
            }
            NotificationCenter.default.publisher(for: GlobalShortcut.keyboardLayoutDidChange)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.inputSourceChanged() }
                .store(in: &subscriptions)
        }
        if NotchSupport.routes(.systemNotification) {
            NotchNotificationService.shared.received.sink { [weak self] item in
                self?.presentNotification(item)
            }.store(in: &subscriptions)
        }
        if NotchSupport.routes(.clipboard) {
            let history = ClipboardHistoryService.shared
            history.capturedEntry.receive(on: DispatchQueue.main).sink { [weak self] _ in
                guard let self else { return }
                let text = FeatureStrings.clipboard(L10n.shared.language)
                self.show(NotchNotice(event: .clipboard, title: text.copied,
                                      detail: text.title, symbol: "doc.on.clipboard"))
            }.store(in: &subscriptions)
        }
        // The companion loves being plugged in, so it listens for the charger too.
        if NotchSupport.routes(.battery) || idleContent == .battery || NotchMascotSupport.isEnabled() { startPower() }
    }

    private func showAgentEvent(_ event: AgentUsageEvent) {
        let text = FeatureStrings.notchAgents(L10n.shared.language)
        let locale = L10n.shared.language.formattingLocale()
        func window(_ window: AgentLimitWindow) -> String {
            switch window.kind {
            case .session: return text.session
            case .weekly: return window.scope.map { "\(text.weekly) · \($0)" } ?? text.weekly
            case .other: return window.minutes.map { AgentFormat.duration(TimeInterval($0) * 60, locale: locale, units: 1) }
                ?? text.readoutLimit
            }
        }
        switch event {
        case .finished(let provider, let duration, let cost, _, _):
            show(NotchNotice(event: .agents, title: text.finished(provider.displayName),
                             detail: NotchAgentSupport.finishedDetail(duration: duration, cost: cost,
                                                                      showsCost: NotchAgentSupport.showsFinishCost(),
                                                                      locale: locale),
                             symbol: provider.symbol, agent: provider))
            // After the notice, the companion cheers the finished task.
            reactMascot(.celebrate)
        case .limitWarning(let provider, let limit):
            show(NotchNotice(event: .agents, title: "\(provider.displayName) · \(window(limit))",
                             detail: NotchAgentSupport.limitShare(limit, display: NotchAgentSupport.limitDisplay(),
                                                                  text: text),
                             symbol: "exclamationmark.triangle.fill", agent: provider))
        case .limitReset(let provider, let limit):
            // Work can go on: the companion is glad of it.
            show(NotchNotice(event: .agents, title: "\(provider.displayName) · \(window(limit))",
                             detail: text.limitRenewed, symbol: "arrow.clockwise", agent: provider, mascot: .celebrate))
            reactMascot(.celebrate)
        case .budgetReached(let spent, _, let partial):
            let amount = AgentFormat.cost(spent, partial: partial)
            show(NotchNotice(event: .agents, title: text.budgetTitle, detail: amount, symbol: "dollarsign.circle.fill",
                             accessibilityDetail: text.costDescription(amount, partial: partial)))
        }
    }

    /// Shows the output's current level. False when there is no level to show.
    @discardableResult
    func showCurrentVolume() -> Bool {
        pendingNativeVolumeKey = nil
        let mixer = AppVolumeMixer.shared
        guard let volume = mixer.systemOutputVolume else { return false }
        return showVolume(volume, muted: mixer.systemOutputMuted)
    }

    /// The island's own output controls already show the level they set.
    /// Their changes, and the device's reading that follows, leave the open
    /// header's title in place instead of covering it with the same level.
    func noteOwnVolumeAdjustment() {
        pendingNativeVolumeKey = nil
        ownVolumeAdjustmentUntil = ProcessInfo.processInfo.systemUptime + 1
    }

    private func ownsVolumeAdjustment() -> Bool {
        expanded && ProcessInfo.processInfo.systemUptime < ownVolumeAdjustmentUntil
    }

    private func bindVolumeEvents() {
        pendingNativeVolumeKey = nil
        let mixer = AppVolumeMixer.shared
        volumeDeviceUID = mixer.currentOutputDeviceUID
        volumeBaseline = mixer.systemOutputVolume
        muteBaseline = mixer.systemOutputMuted
        mixer.$systemOutputVolume.combineLatest(mixer.$systemOutputMuted, mixer.$currentOutputDeviceUID)
            .handleEvents(receiveOutput: { [weak self] _, _, deviceUID in
                guard let self, deviceUID != self.volumeDeviceUID else { return }
                self.volumeDeviceUID = deviceUID
                self.volumeBaseline = nil
                self.muteBaseline = nil
                self.pendingNativeVolumeKey = nil
            })
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak mixer] _ in
                guard let mixer else { return }
                // Published fields arrive separately and before assignment. Read
                // the settled device and controls together on the main queue.
                self?.volumeChanged(mixer.systemOutputVolume, muted: mixer.systemOutputMuted)
            }
            .store(in: &subscriptions)
    }

    /// A press handed to macOS is answered by macOS's own volume HUD, so the
    /// island stays out of the levels it moves. A held key, quick presses and
    /// an output that reports one step in parts publish after the key, and
    /// not once for each press. Every reading therefore counts as the key's
    /// until a moment after the last press.
    func noteNativeVolumeKey(_ key: PreciseVolumeMediaKey) {
        pendingNativeVolumeKey = nil
        let mixer = AppVolumeMixer.shared
        guard key != .play, volumeBaseline != nil, let device = volumeDeviceUID,
              device == mixer.currentOutputDeviceUID, mixer.systemOutputVolume?.isFinite == true else { return }
        pendingNativeVolumeKey = NotchNativeVolumeKey(lifetime: mixer.currentOutputControlLifetime,
                                                      generation: mixer.currentOutputKeyGeneration,
                                                      pressedAt: ProcessInfo.processInfo.systemUptime)
    }

    private func followsNativeVolumeKey() -> Bool {
        guard let press = pendingNativeVolumeKey else { return false }
        let mixer = AppVolumeMixer.shared
        guard press.moved(lifetime: mixer.currentOutputControlLifetime, generation: mixer.currentOutputKeyGeneration,
                          at: ProcessInfo.processInfo.systemUptime) else {
            pendingNativeVolumeKey = nil
            return false
        }
        return true
    }

    private func volumeChanged(_ volume: Double?, muted: Bool?) {
        defer { volumeBaseline = volume; muteBaseline = muted }
        guard volumeDeviceUID != nil, let volume, let baseline = volumeBaseline else {
            pendingNativeVolumeKey = nil
            return
        }
        guard volume != baseline || (muteBaseline != nil && muted != muteBaseline) else { return }
        // The level this press moved is already on screen in macOS's own HUD,
        // and a level the island was showing before it is now out of date.
        if followsNativeVolumeKey() {
            if notice?.event == .volume { dismissNotice() }
            return
        }
        guard !ownsVolumeAdjustment() else { return }
        // A level the output set on its own carries no news: adaptive volume
        // rides the level for as long as the room is noisy, and each step
        // used to reschedule the indicator's dismissal, so it never left the
        // screen. Those steps move the state quietly, the way an automatic
        // brightness change raises no notice of its own. Muting always
        // reports, and so does a key step.
        let muteChanged = muteBaseline != nil && muted != muteBaseline
        if !muteChanged {
            let origin = NotchSupport.volumeChangeOrigin(
                from: baseline, to: volume,
                sinceRide: ProcessInfo.processInfo.systemUptime - lastVolumeRide)
            guard origin == .announces else {
                lastVolumeRide = ProcessInfo.processInfo.systemUptime
                return
            }
        }
        lastVolumeRide = -.infinity
        showVolume(volume, muted: muted)
    }

    /// Levels set outside the island, like Command Bar's, report here
    /// too. The observer skips a level that matches the current one and a new
    /// output's first reading. False leaves the confirmation to the caller.
    @discardableResult
    func showVolume(_ volume: Double, muted: Bool? = nil) -> Bool {
        guard volume.isFinite else { return false }
        let value = muted == true ? 0 : min(1, max(0, volume))
        let mixer = AppVolumeMixer.shared
        let output = mixer.outputDevices.first { $0.uid == mixer.currentOutputDeviceUID }
        let symbol: String
        if let output, output.isHeadphones {
            symbol = NotchAccessorySupport.symbol(for: .audio, name: output.name)
        } else {
            let showsMute = muted == true || (!mixer.outputIsMonitorSpeakers && value == 0)
            symbol = showsMute ? "speaker.slash.fill" : "speaker.wave.2.fill"
        }
        let language = L10n.shared.language
        let percent = Int((value * 100).rounded())
        return show(NotchNotice(event: .volume, title: FeatureStrings.notch(language).volume,
                                detail: "\(percent)%", symbol: symbol,
                                accessibilityDetail: muted == true
                                    ? FeatureStrings.brightness(language).mutedVolumeDescription(percent: percent) : nil,
                                level: value))
    }

    /// The Command Bar borrows a Latin layout while it is up and gives it
    /// back on close. Neither switch is news the typist asked for, so each
    /// one marks itself as the app's own.
    func noteOwnInputSourceSwitch(to sourceID: String) {
        ownInputSourceID = sourceID
    }

    private func inputSourceChanged() {
        guard let reading = InputSourceSelection.currentReading(), reading.id != inputSourceID else { return }
        inputSourceID = reading.id
        let isOwnSwitch = reading.id == ownInputSourceID
        ownInputSourceID = nil
        guard !isOwnSwitch else { return }
        // Like the volume reading, the code takes the value's place and the
        // source's own name stands where the meter would.
        show(NotchNotice(event: .inputSource, title: reading.code, detail: reading.name, symbol: "keyboard"))
    }

    private func startPower() {
        guard PowerSampler.hasInternalBattery else { return }
        powerSampler = PowerSampler(smc: nil)
        power = powerSampler?.sample() ?? PowerReading()
        let callback: IOPowerSourceCallbackType = { context in
            guard let context else { return }
            let owner = Unmanaged<NotchService>.fromOpaque(context).takeUnretainedValue()
            owner.powerChanged()
        }
        if let source = IOPSNotificationCreateRunLoopSource(callback, Unmanaged.passUnretained(self).toOpaque())?.takeRetainedValue() {
            powerSource = source
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }
    }

    private func stopPower() {
        if let source = powerSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFRunLoopSourceInvalidate(source)
        }
        powerSource = nil
        powerSampler = nil
    }

    private func powerChanged() {
        guard running, !suspended, let sampler = powerSampler else { return }
        let before = power
        let next = sampler.sample()
        power = next
        let pluggedIn = !before.externalConnected && next.externalConnected
        let low = (next.chargePercent ?? 100) <= 20 && (before.chargePercent ?? 0) > 20
        guard before.externalConnected != next.externalConnected || low
                || (before.isCharging && !next.isCharging && next.chargePercent == 100) else { return }
        let text = FeatureStrings.notch(L10n.shared.language)
        let title = low ? text.lowBattery : next.externalConnected
            ? (next.isCharging ? text.charging : next.chargePercent == 100
                ? text.charged : L10n.shared.s.powerPluggedIn) : text.onBattery
        let charged = next.externalConnected && before.isCharging && !next.isCharging && next.chargePercent == 100
        let reaction = NotchMascotSupport.powerReaction(pluggedIn: pluggedIn, charged: charged, low: low)
        show(NotchNotice(event: .battery, title: title,
                         detail: next.chargePercent.map { "\($0)%" } ?? "",
                         symbol: next.externalConnected ? "battery.100percent.bolt" : "battery.25percent",
                         mascot: reaction))
        if let reaction { reactMascot(reaction) }
    }

    private func syncVisibleConsumers() {
        syncMenuSpaceMonitoring()
        guard running, !suspended else { releaseMonitor(); return }
        if fullscreenCompact {
            CameraPreviewService.shared.hideEmbedded()
            // A copy on another display still shows the song playing.
            let copiesShowMusic = showsCopies && NotchSupport.watchesMusicActivity()
            if copiesShowMusic { NowPlayingService.shared.startIslandFeed() } else { NowPlayingService.shared.stopIslandFeed() }
            releaseMonitor()
            return
        }
        if !NotchCameraSupport.canPresent(expanded: expanded && !showingSections && !showingCommandBar, selected: selected,
            appPanel: showingAppPanel, captureControls: captureControls != nil) {
            CameraPreviewService.shared.hideEmbedded()
        }
        let musicWanted = modules.contains(.music) && ((expanded && (selected == .music || (selected == .controls && NotchSupport.controls().contains(.music)))
            && !showingAppPanel && !showingSections && !showingCommandBar)
            || ((!hiddenUntilHover || NotchSupport.hiddenShowsActivity())
                && (NotchSupport.watchesMusicActivity() || NotchSupport.routes(.track))))
        if musicWanted { NowPlayingService.shared.startIslandFeed() } else { NowPlayingService.shared.stopIslandFeed() }
        let needs = expanded && selected == .system && selectedMetric == nil && modules.contains(.system) && !showingAppPanel
            && !showingSections && !showingCommandBar
        var detailNeeds = expanded && !showingSections ? selectedMetric?.monitorNeeds ?? .none : .none
        if needs, AppFeature.monitorDisk.isAvailable { detailNeeds.disk = true }
        SystemMonitor.shared.setNotchDetailNeeds(detailNeeds)
        if needs != notchNeedsMonitor {
            notchNeedsMonitor = needs
            SystemMonitor.shared.setNotchVisible(needs)
        }
    }

    private func releaseMonitor() {
        SystemMonitor.shared.setNotchDetailNeeds(.none)
        guard notchNeedsMonitor else { return }
        notchNeedsMonitor = false
        SystemMonitor.shared.setNotchVisible(false)
    }
}

// MARK: - Companion

extension NotchService {
    /// Visits come every few minutes while the island rests. One is set up at
    /// a time, minutes ahead. Nothing ticks in between, and the stroll itself
    /// is Core Animation's to draw.
    fileprivate func syncMascotVisits() {
        let visits = running && NotchMascotSupport.visits()
        let frequency = NotchMascotSupport.visitFrequency()
        defer { mascotVisitsWereOn = visits; mascotFrequencyAtSync = frequency }
        guard visits else {
            nextMascotVisitWork?.cancel(); nextMascotVisitWork = nil
            // Visits turned off only stop coming: what plays now, a stroll, a
            // reaction or an entrance, plays out, and switched off it says
            // goodbye once back in its place. A stopped island ends everything.
            if let visit = mascotVisit, visit.kind != .farewell, !running { endMascotVisit() }
            return
        }
        // Turned on just now: it says hello almost at once. Coming out from
        // behind the camera as it is switched on is that hello already.
        if !mascotVisitsWereOn {
            if mascotVisit?.kind != .arrive {
                scheduleMascotVisit(after: NotchMascotSupport.welcomeDelay, greeting: .wink)
            }
        } else if mascotVisit == nil, nextMascotVisitWork == nil || mascotFrequencyAtSync != frequency {
            // A new pace takes effect now, not after the visit already planned.
            scheduleMascotVisit(after: NotchMascotSupport.nextVisitDelay(frequency))
        }
    }

    fileprivate func scheduleMascotVisit(after delay: TimeInterval, greeting: NotchMascotMood? = nil) {
        nextMascotVisitWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.beginMascotVisit(greeting: greeting) }
        nextMascotVisitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// `asked` is a hello Settings asked for, which comes whatever the visits.
    private func beginMascotVisit(greeting: NotchMascotMood?, asked: Bool = false) {
        nextMascotVisitWork = nil
        guard asked || NotchMascotSupport.visits() else { return }
        // Busy, hidden or out of room: it tries again on its next visit.
        guard canHostMascotVisit(), mascotVisit == nil else {
            scheduleMascotVisit(after: NotchMascotSupport.nextVisitDelay())
            return
        }
        // Low Power Mode keeps it at rest, and a pending visit simply comes later.
        guard asked || !ProcessInfo.processInfo.isLowPowerModeEnabled else {
            scheduleMascotVisit(after: NotchMascotSupport.nextVisitDelay())
            return
        }
        // Free to roam, it now and then hops out onto the desktop instead.
        if !asked, NotchMascotSupport.goesOnExcursions(), mascotRestsInView,
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
           Double.random(in: 0..<1) < NotchMascotSupport.excursionChance {
            beginMascotDesktop(grabbedAt: nil)
            return
        }
        // Without motion a stroll over an activity hides its strip for
        // seconds: it waits for the island to rest, and a hello asked for
        // plays in its own wing. Hidden in an island with nothing else to
        // show, it covers nothing and comes out all the same.
        let coversNothing = mascotRestsInView || (mascotTucked && idleContent == .none && compactActivity == nil)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, !coversNothing {
            if asked { beginMascotCameo(.celebrate) } else { scheduleMascotVisit(after: NotchMascotSupport.nextVisitDelay()) }
            return
        }
        let visit = NotchMascotVisit(id: UUID(), kind: mascotRestsInView ? .lap : .pass,
                                     greeting: greeting ?? NotchMascotSupport.greeting(), start: CACurrentMediaTime())
        setMascotVisit(visit)
        // Every stroll ends out of sight or where it rests, so its last frame
        // hands the strip straight back.
        let work = DispatchWorkItem { [weak self] in self?.endMascotVisit() }
        mascotVisitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + visit.duration, execute: work)
    }

    fileprivate func endMascotVisit() {
        mascotVisitWork?.cancel(); mascotVisitWork = nil
        guard let ended = mascotVisit else { return }
        // Gone behind the camera from a reaction over an activity that left
        // meanwhile, it comes back out to its place rather than appear there.
        if ended.kind.reaction != nil, mascotRestsInView, CACurrentMediaTime() >= ended.start + ended.duration - 0.05,
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            // From the moment it went behind the camera, which a late timer missed.
            let back = NotchMascotVisit(id: UUID(), kind: .arrive, greeting: .idle,
                                        start: max(ended.start + ended.duration, CACurrentMediaTime() - 0.1))
            setMascotVisit(back)
            let work = DispatchWorkItem { [weak self] in self?.endMascotVisit() }
            mascotVisitWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + back.duration, execute: work)
            return
        }
        // Switched off while it strolled to its place: it says goodbye from
        // there rather than vanish, as it does switched off at rest.
        if running, !NotchMascotSupport.isEnabled(), !ended.kind.endsOutOfSight, ended.kind != .farewell,
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, idleContent == .none, compactActivity == nil,
           !mascotInBar, canHostMascotVisit() {
            let farewell = NotchMascotVisit(id: UUID(), kind: .farewell, greeting: .happy, start: CACurrentMediaTime())
            setMascotVisit(farewell)
            let work = DispatchWorkItem { [weak self] in self?.endMascotVisit() }
            mascotVisitWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + farewell.duration, execute: work)
            return
        }
        setMascotVisit(nil)
        // A side chosen while it was out takes effect now.
        if mascotSideAtSync != NotchMascotSupport.side() {
            syncMascotSide()
            if mascotVisit != nil { return }
        }
        if running, NotchMascotSupport.visits() { scheduleMascotVisit(after: NotchMascotSupport.nextVisitDelay()) }
    }

    /// Back at rest in view while it reacted over an activity that has gone
    /// meanwhile: standing in its place, or on its way there, it stays once
    /// its reaction is over instead of going behind the camera.
    fileprivate func mascotReturnedToRest() {
        guard let visit = mascotVisit, let reaction = visit.kind.reaction else { return }
        let landed = visit.start + (visit.kind == .linger(reaction) ? 0 : NotchMascotMotion.cameoArrival)
        let now = CACurrentMediaTime()
        // Already on its way behind the camera, it comes back out once gone.
        guard now < landed + NotchMascotMotion.cameoHold(reaction) - 0.05 else { return }
        // It ends where it landed, its reaction playing on there.
        let wait = max(0, landed + 0.05 - now)
        mascotVisitWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.mascotVisit?.id == visit.id else { return }
            if self.mascotRestsInView { self.endMascotVisit(); return }
            // Something took its place again: it leaves as it came for.
            let leave = DispatchWorkItem { [weak self] in self?.endMascotVisit() }
            self.mascotVisitWork = leave
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, visit.start + visit.duration - CACurrentMediaTime()),
                                          execute: leave)
        }
        mascotVisitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    /// Turned on while the closed island rests with nothing else to show, it
    /// hops out from behind the camera as its wings open, or into a capsule
    /// at its near end, and so it does when it stops hiding in the island.
    /// Turned off there, it gives a glad hop and goes behind the camera, and
    /// the wings fold once it is gone, since the farewell keeps it drawn
    /// until then. Hidden in the island, it is gone already.
    fileprivate func stageMascotEntrance(arriving: Bool) {
        // A stroll under way when it is turned off finishes first and says
        // goodbye after. One turned back on mid-farewell comes out from where it went.
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, idleContent == .none,
              compactActivity == nil, !mascotInBar, !mascotOnDesktop, arriving || !mascotTucked, canHostMascotVisit(),
              arriving ? mascotVisit == nil || mascotVisit?.kind == .farewell : mascotVisit == nil else { return }
        let visit = NotchMascotVisit(id: UUID(), kind: arriving ? .arrive : .farewell,
                                     greeting: arriving ? .wink : .happy, start: CACurrentMediaTime())
        mascotVisitWork?.cancel()
        mascotStepBackWork?.cancel(); mascotStepBackWork = nil
        mascotVisit = visit
        mascotStepsAside = false
        // The wings fold the moment a farewell is out of sight.
        let work = DispatchWorkItem { [weak self] in self?.endMascotVisit() }
        mascotVisitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + visit.duration, execute: work)
    }

    // MARK: Hiding when idle

    /// Hiding in the island when idle, as Settings has it. At launch it starts
    /// hidden, and switched on it comes out to say hello and hides a quiet
    /// while later. Turned on, it goes in at once, and turned off, it comes
    /// back out to rest. True when that changes what the closed island holds.
    fileprivate func syncMascotHiding(switchedOn: Bool) -> Bool {
        let hides = NotchMascotSupport.hidesWhenIdle()
        let previous = mascotHidesAtSync
        mascotHidesAtSync = hides
        var toggled = false
        if previous == nil {
            mascotTucked = hides
        } else if switchedOn {
            mascotTucked = false
        } else if previous != hides, mascotOn {
            toggled = true
            if !hides { untuckMascot() } else if !stageMascotTuck() {
                scheduleMascotTuck(after: NotchMascotSupport.hideRetry, now: true)
            }
        }
        if !hides {
            mascotTuckWork?.cancel(); mascotTuckWork = nil
        } else if !mascotTucked, mascotTuckWork == nil {
            // Out of the island, a quiet while is always counting.
            scheduleMascotTuck(after: NotchMascotSupport.hideDelay)
        }
        return toggled
    }

    /// Something happened where it is, or it came to rest: hiding when idle,
    /// it waits a whole quiet while from now before it goes into the island.
    fileprivate func noteMascotStirred() {
        mascotStirred = CACurrentMediaTime()
    }

    /// One of the two resting in the island was patted: the hide starts its
    /// wait over, the pat brings a little experience, and the other one,
    /// if it rests there too, answers with a playful hop.
    func noteMascotPettedInIsland(isFriend: Bool) {
        noteMascotStirred()
        let now = CACurrentMediaTime()
        if now - lastMascotIslandPat >= NotchMascotRPG.islandPatInterval {
            lastMascotIslandPat = now
            NotchMascotBondStore.shared.award(experience: NotchMascotRPG.islandPatExperience)
            NotchMascotRPG.collect(gold: 3)
        }
        guard NotchMascotSupport.reacts(), !mascotOnDesktop, !mascotIslandPlaying,
              mascotFriendRests(on: geometry) else { return }
        let event = NotchMascotReactionEvent(id: UUID(), reaction: .bounce, start: now)
        if isFriend { mascotReaction = event } else { mascotFriendReaction = event }
    }

    /// `now` hides it as soon as it is free, without waiting for quiet.
    private func scheduleMascotTuck(after delay: TimeInterval, now: Bool = false) {
        mascotTuckWork?.cancel()
        // A play between the two is never cut by the hide: it is planned
        // again when the play ends.
        if mascotIslandPlaying {
            mascotTuckWork = nil
            mascotTuckDeferred = true
            return
        }
        let work = DispatchWorkItem { [weak self] in self?.tuckMascotIfQuiet(now: now) }
        mascotTuckWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// A quiet while after it last did anything, it goes into the island,
    /// which takes back its own size. Anything it does meanwhile starts the
    /// while over, and so one check is planned at a time, never a tick.
    private func tuckMascotIfQuiet(now: Bool) {
        mascotTuckWork = nil
        guard running, mascotHidesAtSync == true, !mascotTucked else { return }
        // Out on the desktop, it is not in the island to hide in it.
        if mascotOnDesktop {
            scheduleMascotTuck(after: NotchMascotSupport.hideDelay)
            return
        }
        let quiet = CACurrentMediaTime() - mascotStirred
        if !now, quiet < NotchMascotSupport.hideDelay - 0.05 {
            scheduleMascotTuck(after: NotchMascotSupport.hideDelay - quiet)
            return
        }
        // The pointer on it looks at it or pets it, and it stays meanwhile.
        if !now, mascotRestsInView, windowHost?.containsHover(NSEvent.mouseLocation) == true {
            scheduleMascotTuck(after: NotchMascotSupport.hideRetry)
            return
        }
        guard stageMascotTuck() else {
            scheduleMascotTuck(after: NotchMascotSupport.hideRetry, now: now)
            return
        }
        refreshPresentation()
    }

    /// Hides it in the island. Where the closed island shows it at rest, it
    /// yawns and hops in behind the camera, or walks out at a capsule's far
    /// end, and the wings fold once it is gone. Anywhere else it is simply
    /// in there when the island rests again. False while it is busy with a
    /// visit, a reaction, the Command Bar or the island opening around it.
    private func stageMascotTuck() -> Bool {
        // A reaction still waiting to be seen comes first. One past its time never will be.
        let reacting = pendingMascotReaction.map { CACurrentMediaTime() <= $0.deadline } ?? false
        guard mascotVisit == nil, !reacting, !mascotBridging, !mascotInBar, !mascotOnDesktop else { return false }
        let shown = mascotRestsInView && canHostMascotVisit()
        mascotTucked = true
        mascotTuckWork?.cancel(); mascotTuckWork = nil
        guard shown, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return true }
        let tuck = NotchMascotVisit(id: UUID(), kind: NotchMascotSupport.hideAway, greeting: .idle,
                                    start: CACurrentMediaTime())
        mascotVisitWork?.cancel()
        mascotStepBackWork?.cancel(); mascotStepBackWork = nil
        mascotVisit = tuck
        // An activity arriving as it yawns finds its wing covered, as for any
        // reaction it stays to play, and has it back as the companion goes
        // behind the camera, timed as setMascotVisit times every reaction.
        mascotStepsAside = true
        if let handBack = NotchMascotMotion.handBack(of: tuck.kind, floats: geometry.floats) {
            let back = DispatchWorkItem { [weak self] in
                self?.mascotStepBackWork = nil
                self?.mascotStepsAside = false
            }
            mascotStepBackWork = back
            DispatchQueue.main.asyncAfter(deadline: .now() + handBack, execute: back)
        }
        let work = DispatchWorkItem { [weak self] in self?.endMascotVisit() }
        mascotVisitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + tuck.duration, execute: work)
        return true
    }

    /// Hiding turned off: it comes back out to rest, as when switched on.
    private func untuckMascot() {
        guard mascotTucked else { return }
        mascotTucked = false
        if !expanded { stageMascotEntrance(arriving: true) }
    }

    /// Ends any dress-up play on the desktop when the companion's item is picked in Settings.
    func pickMascotAccessory() {
        mascotDesktop.wearChosenAccessory()
        if UserDefaults.standard.string(forKey: DefaultsKey.notchMascotFriendAccessory)?.isEmpty ?? true {
            mascotFriend.wearChosenAccessory()
        }
    }

    /// Something was bought for the figure `style`: a reward seen at once.
    /// Out on the desktop it puts the thing on and shows it off; resting in
    /// the island the companion plays the thing's trick where it sits; and
    /// a notice says what was bought and for whom.
    func celebrateMascotPurchase(_ item: NotchMascotAccessory, for style: NotchMascotStyle) {
        let life = FeatureStrings.notchMascotLife(L10n.shared.language)
        let who = style == NotchMascotShop.activeStyle() && !NotchMascotBondStore.shared.displayName.isEmpty
            ? NotchMascotBondStore.shared.displayName : NotchMascotFusionDirector.name(of: style)
        if let one = mascotGang.member(of: style) {
            one.showOff(item)
        } else if style == NotchMascotShop.activeStyle(), !mascotIslandPlaying, mascotItemUseFits,
                  let use = NotchMascotItemUse.of(item, style: style) {
            var score = NotchMascotIslandPlay.Score(byLeader: true)
            score.act(0, starter: .celebrate)
            score.burst(0.1, .coins, onStarter: true)
            score.marker(0.3, FeatureStrings.notchMascotCraft(L10n.shared.language).newThing.uppercased(), onStarter: true)
            score.append(NotchMascotIslandPlay.Score(byLeader: true, beats: use.islandBeats(byLeader: true)), after: 1.2)
            lastMascotItemUse = CACurrentMediaTime()
            startMascotIslandPlay(NotchMascotIslandPlay(kind: .item(item), beats: score.beats), solo: true)
        }
        let shown = show(NotchNotice(event: .companion, title: life.unlockedAccessory(life.name(of: item)), detail: who,
                                     symbol: "bag.fill", mascot: .celebrate))
        if !shown { reactMascot(.celebrate, countsAsMoment: false) }
    }

    /// Settings asks it to try what it wears: out on the desktop, it does
    /// its own thing with it there. True when it did.
    @discardableResult
    func useMascotItemOnDesktop() -> Bool {
        guard mascotDesktop.isOut else { return false }
        mascotDesktop.wearChosenAccessory()
        guard let use = NotchMascotItemUse.of(mascotDesktop.playLook.accessory, style: mascotDesktop.playLook.style)
        else { return false }
        mascotDesktop.useItem(use)
        return true
    }
    // MARK: Occasions
    /// The Mac or the calendar brought `occasion`: the companion shows it out
    /// on the desktop or resting in the island, or as soon as it can.
    func playMascotOccasion(_ occasion: NotchMascotOccasion) {
        guard NotchMascotSupport.reacts() else { return }
        if tryMascotOccasion(occasion) {
            pendingMascotOccasion = nil
        } else {
            pendingMascotOccasion = (occasion, CACurrentMediaTime() + 120)
        }
    }
    private func tryMascotOccasion(_ occasion: NotchMascotOccasion) -> Bool {
        // Out on the desktop in Low Power Mode it does nothing of its own:
        // the moment waits, as it does while the companion is busy.
        if mascotOnDesktop { return !ProcessInfo.processInfo.isLowPowerModeEnabled && mascotDesktop.show(occasion) }
        guard !mascotIslandPlaying, mascotItemUseFits else { return false }
        startMascotIslandPlay(NotchMascotIslandPlay(kind: .occasion(occasion), beats: occasion.islandBeats(byLeader: true)),
                              solo: true)
        return true
    }
    /// On the island's slow tick: a waiting occasion, the day's own once a
    /// day, and fireworks as a new year starts.
    private func checkMascotOccasions() {
        if let pending = pendingMascotOccasion {
            if CACurrentMediaTime() > pending.until || tryMascotOccasion(pending.occasion) { pendingMascotOccasion = nil }
        }
        guard NotchMascotSupport.reacts() else { return }
        let defaults = UserDefaults.standard
        let now = Date()
        let key = NotchMascotSpecialDays.key(for: now)
        guard defaults.string(forKey: DefaultsKey.notchMascotDayShown) != key else { return }
        if NotchMascotSpecialDays.isNewYearMidnight(now) {
            defaults.set(key, forKey: DefaultsKey.notchMascotDayShown)
            mascotMidnightFireworks()
            return
        }
        let birthday = NotchMascotSpecialDays.birthday(from: defaults.string(forKey: DefaultsKey.notchMascotBirthday))
        guard let day = NotchMascotSpecialDays.moment(on: now, birthday: birthday), tryMascotOccasion(day) else { return }
        defaults.set(key, forKey: DefaultsKey.notchMascotDayShown)
    }
    /// The new year comes in: fireworks over the screen, the companion
    /// cheering where it is.
    private func mascotMidnightFireworks() {
        if mascotOnDesktop, !ProcessInfo.processInfo.isLowPowerModeEnabled, mascotDesktop.show(.newYear) { return }
        if let screen = NSScreen.main, let canvas = mascotFireworks.layer(over: screen) {
            NotchMascotOccasionArt.fireworks(in: canvas, area: CGRect(origin: .zero, size: screen.frame.size), duration: 10)
            mascotFireworksWork.forEach { $0.cancel() }
            let sky = NotchMascotSoundMap.pan(screenX: screen.frame.midX, across: NSScreen.screens.map(\.frame))
            mascotFireworksWork = stride(from: 0.4, to: 9.5, by: 0.8).map { at in
                let pan = NotchMascotSoundMap.pan(Float.random(in: -0.8...0.8), about: sky)
                let work = DispatchWorkItem { NotchMascotSound.play(.boom, pan: pan) }
                DispatchQueue.main.asyncAfter(deadline: .now() + at, execute: work)
                return work
            }
            let close = DispatchWorkItem { [weak self] in
                self?.mascotFireworks.close()
                self?.mascotFireworksWork.removeAll()
            }
            mascotFireworksWork.append(close)
            DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: close)
        }
        _ = tryMascotOccasion(.newYear)
    }
    /// The hollow voice: the companion comes out and shows the next of the
    /// Mac's and the calendar's moments, whatever the Mac and the date are.
    func previewMascotOccasion() {
        guard NotchMascotSupport.isEnabled() else { return }
        let all = NotchMascotOccasion.allCases
        let occasion = all[nextPreviewedOccasion % all.count]
        nextPreviewedOccasion += 1
        let wasOut = mascotOnDesktop
        if !wasOut { beginMascotDesktop(grabbedAt: nil) }
        DispatchQueue.main.asyncAfter(deadline: .now() + (wasOut ? 0.4 : 2.8)) { [weak self] in
            guard let self, self.mascotOnDesktop else { return }
            self.mascotDesktop.show(occasion)
        }
    }
    /// Settings asks it to say hello now: a stroll where it rests or over
    /// what the closed island shows, or a glad hop where the open island
    /// keeps it. False when the island has no room for it at the moment.
    @discardableResult
    func greetMascot() -> Bool {
        guard NotchMascotSupport.isEnabled(), mascotVisit == nil else { return false }
        if mascotResidentShows {
            mascotReaction = NotchMascotReactionEvent(id: UUID(), reaction: .celebrate, start: CACurrentMediaTime())
            return true
        }
        guard canHostMascotVisit() else { return false }
        nextMascotVisitWork?.cancel()
        beginMascotVisit(greeting: .wink, asked: true)
        return mascotVisit != nil
    }

    /// A visit needs the closed island on screen with room for the companion,
    /// whatever it shows. The companion coming back from the bar is not out in it.
    private func canHostMascotVisit(returning: Bool = false) -> Bool {
        showsSystemFeedback && !hiddenUntilHover && (returning || (!mascotInBar && !mascotOnDesktop))
            && !expanded && !peeking && !dragPlaceholder && notice == nil
            && captureControls == nil && !showsCompactActivityPicker && !fullscreenCompact
            && panel?.isVisible == true && mascotHasRoom
    }

    /// Whether the closed island has room for the companion: a wing beside
    /// the camera wide enough for it, at rest or in the activity's strip,
    /// or a capsule.
    private var mascotHasRoom: Bool {
        guard let activity = compactActivity else { return geometry.floats || geometry.restingWingWidth > 0 }
        return mascotTrack(overActivityStrip: compactStripSize(for: activity, companion: compactCompanion)) != nil
    }

    /// Where the companion comes out over the activity strip of `size` the
    /// island shows, or nil when that strip has no room for it.
    func mascotTrack(overActivityStrip size: CGSize) -> NotchMascotTrack? {
        // Switched off, a visit under way still plays out over the strip.
        guard mascotOn || mascotVisit != nil else { return nil }
        return NotchMascotSupport.track(overActivity: geometry.floats ? geometry : compactActivityGeometry, size: size,
                                        side: mascotSide)
    }

    /// It rests in the closed island now, rather than only visiting it.
    private var mascotRestsInView: Bool { mascotAtRest && compactActivity == nil }

    /// Open beside a camera, the island keeps the companion where it rests
    /// closed, in the top row beside the camera, so the island opens around
    /// it. The row must leave it room: free when the header sits below the
    /// camera, or past the title or the actions on its side of the camera.
    var mascotResidentShows: Bool {
        guard mascotOn, !mascotInBar, !mascotOnDesktop, expanded, !showingCommandBar, captureControls == nil,
              !dragPlaceholder, !noticeExpanded, geometry.isNotched, !geometry.floats else { return false }
        let header = expandedGeometry
        guard header.headerCameraGap > 0 else { return true }
        let side = (contentSize.width - header.headerCameraGap) / 2
        let lane = NotchMascotSupport.residentLane(stripHeight: geometry.stripHeight)
        switch mascotSide {
        case .left:
            // A level shown in the header, or the sections' search, fills that side.
            guard !showingSections, notice?.level == nil else { return false }
            return header.headerTitleWidth + lane <= side
        case .right:
            return headerActionsWidth + lane <= side
        }
    }

    /// Open below the menu bar, the floating island leaves the companion up
    /// in the bar, where it rests while the island is closed, to watch what
    /// happens below, as the open island beside a camera keeps it, tucked
    /// away or not. Not in full screen, with no bar to stand in, nor while
    /// it is out in the Command Bar.
    private var mascotPerches: Bool {
        running && !suspended && expanded && geometry.floatsBelowMenuBar && !hiddenInFullscreen
            && mascotOn && !mascotInBar && !mascotOnDesktop && captureControls == nil && !dragPlaceholder
            && windowHost != nil && NotchMascotSupport.perchesWhenOpen()
    }

    private func syncMascotPerch() {
        if mascotPerches {
            // The friend that lives with it perches too, on the other side,
            // unless it is out on the desktop.
            let friend = mascotFriendOut ? nil : NotchMascotSupport.desktopFriend()
            mascotPerch.show(geometry: geometry, look: NotchMascotSupport.look(), mood: mascotRestingMood,
                             visibleInCaptures: NotchSupport.showsInCaptures(), side: friend == nil ? 0 : -1)
            if let friend {
                mascotFriendPerch.show(geometry: geometry, look: friend, mood: mascotRestingMood,
                                       visibleInCaptures: NotchSupport.showsInCaptures(), side: 1)
            } else if mascotFriendPerch.isShown {
                mascotFriendPerch.hide()
            }
        } else {
            if mascotPerch.isShown { mascotPerch.hide() }
            if mascotFriendPerch.isShown { mascotFriendPerch.hide() }
        }
    }

    /// The header's actions beside the camera: its menu, and the update
    /// button while one is offered or under way.
    private var headerActionsWidth: CGFloat {
        switch UpdateService.shared.state {
        case .available, .downloading, .installing: return 28 + 6 + 120
        default: return 28
        }
    }

    /// Where the open island keeps it, in a surface `width` wide: the same
    /// place beside the camera it rests in when the island is closed.
    func mascotResidentTrack(surfaceWidth width: CGFloat) -> NotchMascotTrack {
        let wing = (width - geometry.cameraWidth) / 2
        return NotchMascotSupport.track(stripWidth: width, stripHeight: geometry.stripHeight,
                                        wing: wing, cameraWidth: geometry.cameraWidth, floats: false,
                                        bodyHeight: geometry.stripBodyHeight, side: mascotSide)
    }

    // MARK: Command Bar

    /// Where a drop for the Command Bar leaves the closed island: its visible
    /// shape on screen, a capsule without the margins it floats in, or nil
    /// when the island cannot show one. The bar opens on the display the
    /// pointer is on, so the island must be there.
    func commandBarDropSource() -> CGRect? {
        guard acceptsSystemFeedback, !hiddenUntilHover, !fullscreenCompact, !expanded, captureControls == nil,
              panel?.isVisible == true, let frame = windowHost?.visibleFrame, !frame.isEmpty,
              // The top pixel row is the screen's too, where CGRect.contains says no.
              NSMouseInRect(NSEvent.mouseLocation, geometry.screen, false) else { return nil }
        let gap = geometry.floatingGap ?? 0
        return frame.insetBy(dx: 0, dy: min(gap, frame.height / 2 - 1))
    }

    /// Opens the island around the Command Bar and hands over its panel,
    /// which then holds the keyboard. Nil when the island cannot open here.
    @MainActor
    func presentCommandBar() -> NSPanel? {
        guard NotchSupport.isEnabled(), acceptsUserInteraction, !hiddenInFullscreen, captureControls == nil,
              !heldDrag, NSMouseInRect(NSEvent.mouseLocation, geometry.screen, false), let panel else { return nil }
        // The keyboard first, before the island changes shape, so keys typed
        // right after the shortcut wait here for the bar's field.
        panel.acceptsKeyFocus = true
        panel.makeKey()
        (NSApp.delegate as? AppDelegate)?.closePopover(preservingNotch: true)
        hoverState.open()
        hoverWork?.cancel()
        if !expanded { removeHoverExitMonitors() }
        mutatePresentation(transitionContent: expanded ? .replace : .reveal) {
            showingCommandBar = true
            showingAppPanel = false
            showingSections = false
            selectedMetric = nil
            peeking = false
            openedByHover = false
            expanded = true
            if notice?.notificationID != nil { noticeWork?.cancel(); noticeWork = nil; notice = nil; noticeExpanded = false }
        }
        inside = windowHost?.containsHover(NSEvent.mouseLocation) == true
        installEventMonitors()
        syncVisibleConsumers()
        panel.makeKey()
        return panel
    }

    // MARK: Out on the desktop

    /// The companion's centre on screen where it rests in the closed island,
    /// and its size there.
    private var mascotRestScreenPoint: (center: CGPoint, size: CGFloat) {
        if geometry.floats {
            let track = NotchMascotSupport.track(stripWidth: geometry.collapsed.width, stripHeight: geometry.stripHeight,
                                                 wing: 0, cameraWidth: 0, floats: true,
                                                 bodyHeight: geometry.stripBodyHeight)
            let top = geometry.screen.maxY - geometry.floatingDrop
            let width = restingCapsuleSize(on: geometry).width
            // Beside a friend configured for the island, it rests at its end of the capsule.
            if let pair = mascotCapsulePair(on: geometry) {
                return (CGPoint(x: geometry.screen.midX + pair.companion.rest - width / 2, y: top - track.baseline),
                        track.size)
            }
            if restingCenterText != nil {
                let rest = NotchCapsuleLayout.restingCenterMascotRest(geometry)
                return (CGPoint(x: geometry.screen.midX + rest - width / 2, y: top - track.baseline), track.size)
            }
            return (CGPoint(x: geometry.screen.midX, y: top - track.baseline), track.size)
        }
        let track = mascotClosedTrack
        return (CGPoint(x: geometry.screen.midX + mascotClosedOffset, y: geometry.screen.maxY - track.baseline), track.size)
    }

    /// Where it goes back into the closed island from the desktop: behind the
    /// camera, which its homecoming hops out from, or where it rests in a
    /// capsule. Nil with the island stopped.
    private func mascotDesktopEntrance() -> (center: CGPoint, size: CGFloat, screenTop: CGFloat)? {
        guard running, panel != nil else { return nil }
        let rest = mascotRestScreenPoint
        let x = geometry.floats ? rest.center.x : geometry.screen.midX
        return (CGPoint(x: x, y: rest.center.y), rest.size, geometry.screen.maxY)
    }

    /// Whether a press at `point` lands on the companion resting in the
    /// closed island, which a drag then pulls out onto the desktop.
    func mascotGrabbable(at point: CGPoint) -> Bool { mascotGrabTarget(at: point) != nil }

    /// Which companion resting in the closed island a press at `point` lands on.
    private func mascotGrabTarget(at point: CGPoint) -> MascotGrabTarget? {
        guard NotchMascotSupport.roamsDesktop() else { return nil }
        func reaches(_ rest: (center: CGPoint, size: CGFloat)) -> Bool {
            // A grab reaches a little past the sprite, not across the island:
            // clicks between companions still open the capsule.
            let reach = min(max(rest.size / 2 + 12, 24), 40)
            return abs(point.x - rest.center.x) <= reach && abs(point.y - rest.center.y) <= reach
        }
        // A song's dancing companion is out at the strip's end; with any other
        // activity the companion is not drawn, so there is nothing to grab.
        let dancing = musicStripDancerFrame.map { (center: CGPoint(x: $0.midX, y: $0.midY), size: $0.width) }
        if !mascotOnDesktop, mascotVisit == nil, !expanded, !peeking, !dragPlaceholder,
           let rest = dancing ?? (mascotRestsInView ? mascotRestScreenPoint : nil),
           reaches(rest) {
            return .companion
        }
        if !mascotFriendOut, NotchMascotSupport.desktopFriend() != nil, !mascotFriendSteppedAside,
           compactActivity == nil, !expanded,
           let rest = mascotFriendEntrance(), reaches((rest.center, rest.size)) {
            return .friend
        }
        return nil
    }

    /// A drag that began on a resting companion: it comes out as it starts,
    /// and the desktop carries it from then on.
    func mascotGrab(_ grab: NotchMascotGrab) {
        switch grab {
        case .began(let point):
            mascotGrabTarget = mascotGrabTarget(at: point)
            switch mascotGrabTarget {
            case .companion: beginMascotDesktop(grabbedAt: point)
            case .friend: beginMascotFriend(grabbedAt: point)
            case nil: break
            }
        case .moved, .ended:
            switch mascotGrabTarget {
            case .companion: if mascotOnDesktop { mascotDesktop.continueGrab(grab) }
            case .friend: if mascotFriendOut { mascotFriend.continueGrab(grab) }
            case nil: break
            }
            if case .ended = grab { mascotGrabTarget = nil }
        }
    }

    /// The companion leaves the closed island for the desktop: pulled out by
    /// the pointer at `pointer`, or hopping out on its own with nil.
    private func beginMascotDesktop(grabbedAt pointer: CGPoint?) {
        guard !mascotOnDesktop, NotchMascotSupport.roamsDesktop() else { return }
        let rest = mascotRestScreenPoint
        // Pulled out of the music strip, it starts from the size it danced at.
        let dancer = musicStripDancerFrame
        let origin = dancer.map { CGPoint(x: $0.midX, y: $0.midY) } ?? rest.center
        let originSize = dancer.map(\.width) ?? rest.size
        mascotVisitWork?.cancel(); mascotVisitWork = nil
        mascotStepBackWork?.cancel(); mascotStepBackWork = nil
        mutatePresentation {
            mascotVisit = nil
            mascotStepsAside = false
            mascotOnDesktop = true
        }
        noteMascotStirred()
        mascotDesktop.comeOut(from: origin, fromSize: originSize, look: NotchMascotSupport.look(),
                              mood: mascotRestingMood, grabbedAt: pointer)
        // The friend was already out: now that both are, their first play comes
        // before long, and the friend is no longer alone out there.
        if mascotFriendOut {
            mascotGang.cameOut()
            mascotFriendWork?.cancel(); mascotFriendWork = nil
        }
        // On a walk of its own its friend comes along, and pulled out too
        // where the island has no place for the friend to wait.
        if NotchMascotSupport.desktopFriend() != nil,
           NotchMascotRoam.friendComesAlong(grabbed: pointer != nil, friendRestsInIsland: mascotFriendRests(on: geometry)) {
            scheduleMascotFriend(after: NotchMascotRoam.friendDelay)
        }
    }

    /// The friend hops out of its wing `delay` seconds from now to go with
    /// the companion, if the companion is still out by then.
    private func scheduleMascotFriend(after delay: TimeInterval) {
        mascotFriendWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.mascotFriendWork = nil
            guard self.mascotOnDesktop else { return }
            self.beginMascotFriend(grabbedAt: nil, tagsAlong: true)
        }
        mascotFriendWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// The friend leaves its wing for the desktop: pulled out by the pointer
    /// at `pointer`, or hopping out on its own, outward, with nil.
    private func beginMascotFriend(grabbedAt pointer: CGPoint?, tagsAlong: Bool = false) {
        guard !mascotFriendOut, NotchMascotSupport.roamsDesktop(), let look = NotchMascotSupport.desktopFriend(),
              let rest = mascotFriendEntrance() else { return }
        mascotFriendTagsAlong = tagsAlong
        mascotGang.cameOut()
        mutatePresentation { mascotFriendOut = true }
        mascotFriend.comeOut(from: rest.center, fromSize: rest.size, look: look, mood: mascotRestingMood,
                             grabbedAt: pointer, hop: mascotSide.other == .left ? -1 : 1)
    }

    /// Where the friend goes back into the closed island: its wing, or,
    /// where there is none, behind the camera like the companion. Nil with
    /// the island stopped.
    private func mascotFriendEntrance() -> (center: CGPoint, size: CGFloat, screenTop: CGFloat)? {
        guard running, panel != nil else { return nil }
        if let pair = mascotCapsulePair(on: geometry) {
            let width = restingCapsuleSize(on: geometry).width
            let top = geometry.screen.maxY - geometry.floatingDrop
            return (CGPoint(x: geometry.screen.midX + pair.friend.rest - width / 2, y: top - pair.friend.baseline),
                    pair.friend.size, geometry.screen.maxY)
        }
        guard !geometry.floats, geometry.restingWingWidth > 0 else { return mascotDesktopEntrance() }
        let track = mascotFriendTrack(on: geometry)
        return (CGPoint(x: geometry.screen.midX + track.rest - geometry.collapsed.width / 2,
                        y: geometry.screen.maxY - track.baseline), track.size, geometry.screen.maxY)
    }

    /// The friend landed back in its wing.
    private func mascotFriendCameHome() {
        mascotGang.wentIn()
        mascotFriendTagsAlong = false
        mutatePresentation { mascotFriendOut = false }
    }

    /// Both go back into the island, one after the other, so neither is
    /// left out on the desktop on its own: the friend follows the companion
    /// home, or the companion the friend.
    func dismissBothToIsland() {
        mascotGang.cancel()
        mascotFriendWork?.cancel(); mascotFriendWork = nil
        if mascotOnDesktop { mascotDesktop.goHome() }
        if mascotFriendOut { mascotFriend.goHome() }
    }

    private func dismissMascotFriend() {
        mascotGang.wentIn()
        mascotFriendWork?.cancel(); mascotFriendWork = nil
        mascotFriendTagsAlong = false
        mascotFriend.dismiss()
        if mascotFriendOut { mascotFriendOut = false }
    }

    /// The friend resting in the island answers `event` with its own take
    /// on it a moment later.
    private func echoMascotFriend(_ event: NotchMascotReactionEvent?) {
        mascotFriendEchoWork?.cancel(); mascotFriendEchoWork = nil
        guard !mascotIslandPlaying, let event, let echo = NotchMascotPlay.echo(of: event.reaction),
              mascotFriendRests(on: geometry) else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.mascotFriendEchoWork = nil
            self?.mascotFriendReaction = NotchMascotReactionEvent(id: UUID(), reaction: echo, start: CACurrentMediaTime())
        }
        mascotFriendEchoWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Double.random(in: NotchMascotPlay.echoDelay), execute: work)
    }

    // MARK: Plays in the island

    /// Both rest in the closed island, in view, with nothing else going on
    /// there: room for a play between them.
    private var mascotIslandPlayFits: Bool {
        running && mascotRestsInView && mascotVisit == nil && !mascotBridging && !expanded && notice == nil
            && pendingMascotReaction == nil && mascotShows(on: geometry) && mascotFriendRests(on: geometry)
            && !mascotFriendSteppedAside && !mascotFriendOut
    }

    /// While the island cannot show, locked, asleep or with its display
    /// away, the companion's background life stops: its slow look, a play
    /// under way, the fireworks, its automatic moods and the cheat listener.
    /// `syncWithPreferences()` starts them again when the island returns, and
    /// the first look then counts the whole pause toward the hourglass.
    private func suspendMascotLife() {
        mascotIslandPlayTick?.cancel(); mascotIslandPlayTick = nil
        endMascotIslandPlay()
        mascotFireworksWork.forEach { $0.cancel() }
        mascotFireworksWork.removeAll()
        mascotFireworks.close()
        NotchMascotAutomation.shared.sync(islandRunning: false)
        NotchMascotCheats.shared.stop()
        // Hearts, the hourglass and gold are kept before the Mac may shut down.
        NotchMascotRPG.flush()
    }

    /// Looks now and then for a moment to play, while the island runs.
    private func scheduleMascotIslandPlayTick() {
        guard NotchMascotSupport.isEnabled() else {
            mascotIslandPlayTick?.cancel(); mascotIslandPlayTick = nil
            lastMascotRPGTick = CACurrentMediaTime()
            NotchMascotRPG.flush()
            return
        }
        guard mascotIslandPlayTick == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.mascotIslandPlayTick = nil
            guard self.running, NotchMascotSupport.isEnabled() else { return }
            let now = CACurrentMediaTime()
            NotchMascotRPG.tick(elapsed: now - self.lastMascotRPGTick, level: NotchMascotSupport.shownLevel())
            self.lastMascotRPGTick = now
            self.startMascotIslandPlayIfDue()
            self.startMascotItemUseIfDue()
            self.checkMascotOccasions()
            self.scheduleMascotIslandPlayTick()
        }
        mascotIslandPlayTick = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: work)
    }

    private func startMascotIslandPlayIfDue() {
        let now = CACurrentMediaTime()
        guard !mascotIslandPlaying, NotchMascotSupport.friendsPlay(), NotchMascotSupport.reacts(),
              let friend = mascotFriendLook else { return }
        // Apart, or something else going on: once back together, they
        // settle a while before they play.
        guard mascotIslandPlayFits else { lastMascotIslandPlay = max(lastMascotIslandPlay, now - 10); return }
        // Fresh from a reaction, it lets that one finish first.
        guard now - mascotStirred >= 3 else { return }
        // Something asked for from the Pocket Card goes first.
        if let pending = pendingMascotPlay {
            pendingMascotPlay = nil
            startMascotIslandPlay(pending)
            return
        }
        let leaderLook = NotchMascotSupport.look()
        let context = NotchMascotIslandPlay.Context(
            since: now - lastMascotIslandPlay,
            music: NowPlayingService.shared.playback?.isPlaying == true,
            hour: Calendar.current.component(.hour, from: Date()),
            recent: mascotIslandPlaysRecent,
            leaderWears: leaderLook.accessory,
            friendWears: friend.accessory,
            leaderStyle: leaderLook.style,
            friendStyle: friend.style,
            leaderForm: leaderLook.form,
            friendForm: friend.form,
            rpg: NotchMascotRPG.snapshot())
        guard let play = NotchMascotIslandPlay.next(in: context, random: { Double.random(in: 0..<1) }) else { return }
        startMascotIslandPlay(play)
    }

    /// Resting in the closed island, in view, with nothing else going on
    /// there: room for one of them to do its thing with what it wears.
    private var mascotItemUseFits: Bool {
        running && mascotRestsInView && mascotVisit == nil && !mascotBridging && !expanded && notice == nil
            && pendingMascotReaction == nil && mascotShows(on: geometry)
    }
    /// Now and then one of the two resting there does its own thing with
    /// what it wears: a move shows as its reaction, with the thing's bursts.
    private func startMascotItemUseIfDue() {
        let now = CACurrentMediaTime()
        guard !mascotIslandPlaying, !mascotOnDesktop, NotchMascotSupport.reacts(), mascotItemUseFits,
              now - mascotStirred >= 3,
              NotchMascotItemUse.shouldStart(since: now - lastMascotItemUse, interval: NotchMascotItemUse.islandInterval,
                                             chance: NotchMascotItemUse.islandChance, random: Double.random(in: 0..<1))
        else { return }
        lastMascotItemUse = now
        // Now and then what one holds is thrown across the room instead.
        if Double.random(in: 0..<1) < NotchMascotChain.islandChance, startMascotIslandChain() { return }
        var users: [(byLeader: Bool, item: NotchMascotAccessory, style: NotchMascotStyle)] = []
        let leader = NotchMascotSupport.look()
        if leader.style.takesAccessory { users.append((true, leader.accessory, leader.style)) }
        if mascotFriendRests(on: geometry), !mascotFriendSteppedAside, !mascotFriendOut, let friend = mascotFriendLook,
           friend.style.takesAccessory {
            users.append((false, friend.accessory, friend.style))
        }
        guard let user = users.filter({ NotchMascotItemUse.of($0.item, style: $0.style) != nil }).randomElement(),
              let use = NotchMascotItemUse.of(user.item, style: user.style)?.settled() else { return }
        let beats = use.islandBeats(byLeader: user.byLeader)
        guard !beats.isEmpty else { return }
        startMascotIslandPlay(NotchMascotIslandPlay(kind: .item(user.item), beats: beats), solo: true)
    }
    /// The two resting in the island set off a chain: one throws what it
    /// holds or breathes across the room, the other takes it its own way and
    /// may throw something back. True when it started.
    @discardableResult
    func startMascotIslandChain() -> Bool {
        guard !mascotIslandPlaying, !mascotOnDesktop, NotchMascotSupport.reacts(), mascotItemUseFits,
              mascotFriendRests(on: geometry), !mascotFriendSteppedAside, !mascotFriendOut,
              let friend = mascotFriendLook else { return false }
        let leader = NotchMascotSupport.look()
        let members = [leader, friend].enumerated().map { index, look in
            NotchMascotChainMember(look.style.takesAccessory ? look.accessory : .none, look.style, x: CGFloat(index),
                                   formed: look.form != nil)
        }
        let starters = members.indices.filter {
            NotchMascotChain.emission(item: members[$0].item, style: members[$0].style) != nil
        }
        guard let starter = starters.randomElement(),
              let plan = NotchMascotChain.plan(members, starter: starter)?.settled() else { return false }
        NotchMascotChainLog.record(plan)
        startMascotIslandPlay(NotchMascotChain.islandPlay(plan, item: members[starter].item))
        return true
    }
    /// The Pocket Card asks for `play`: it plays now where the closed island
    /// shows the two at rest, or as soon as the island rests closed again.
    func requestMascotPlay(_ play: NotchMascotIslandPlay) {
        if mascotIslandPlaying { endMascotIslandPlay() }
        if mascotIslandPlayFits { startMascotIslandPlay(play) } else { pendingMascotPlay = play }
    }

    /// The combo the pair plays now by what they wear and are, if any.
    func currentMascotSynergy() -> NotchMascotSynergy? {
        let leader = NotchMascotSupport.look()
        let friend = NotchMascotSupport.desktopFriend() ?? leader
        return NotchMascotSynergyCatalog.resolveSynergy(leaderWears: leader.accessory, friendWears: friend.accessory,
                                                        leaderStyle: leader.style, friendStyle: friend.style,
                                                        leaderForm: leader.form, friendForm: friend.form)
    }

    /// What the pair's own context is, for the plays the card builds.
    private func mascotPlayContext() -> NotchMascotIslandPlay.Context {
        let leader = NotchMascotSupport.look()
        let friend = NotchMascotSupport.desktopFriend() ?? leader
        return NotchMascotIslandPlay.Context(since: .infinity, music: false,
                                             hour: Calendar.current.component(.hour, from: Date()),
                                             leaderWears: leader.accessory, friendWears: friend.accessory,
                                             leaderStyle: leader.style, friendStyle: friend.style,
                                             leaderForm: leader.form, friendForm: friend.form,
                                             rpg: NotchMascotRPG.snapshot())
    }

    /// The card's combo button: the pair's own combo, or a quest when theirs is not there.
    @discardableResult
    func playMascotCombo() -> NotchMascotSynergy? {
        let synergy = currentMascotSynergy()
            ?? NotchMascotSynergyCatalog.synergies(in: .quests).randomElement()
        guard let synergy else { return nil }
        let context = mascotPlayContext()
        let starter = synergy.starterIsLeader(leaderWears: context.leaderWears, friendWears: context.friendWears,
                                              leaderStyle: context.leaderStyle, friendStyle: context.friendStyle,
                                              leaderForm: context.leaderForm, friendForm: context.friendForm,
                                              fallback: Bool.random())
        requestMascotPlay(synergy.play(starterIsLeader: starter))
        return synergy
    }

    /// The card's fruit button: an apple thrown across with a jump and `+500`.
    func throwMascotFruit() {
        let thing = NotchMascotIslandPlay.Thing.snack(.apple)
        var score = NotchMascotIslandPlay.Score(byLeader: Bool.random())
        score.act(0, starter: .perk)
        score.toss(0.3, thing, fromStarter: true)
        score.act(0.3 + NotchMascotIslandPlay.flightLength, starter: .bounce, other: .celebrate)
        score.marker(0.3 + NotchMascotIslandPlay.flightLength, "+500", onStarter: false)
        score.burst(0.3 + NotchMascotIslandPlay.flightLength, .sparkles, onStarter: false)
        NotchMascotRPG.feed(.apple)
        NotchMascotRPG.collect(gold: 8)
        requestMascotPlay(NotchMascotIslandPlay(kind: .snack, beats: score.beats))
    }

    /// The card's door button.
    func enterMascotDoor(_ door: WonderBoySecretDoor) {
        var score = NotchMascotIslandPlay.Score(byLeader: Bool.random())
        NotchMascotIslandPlay.writeDoor(door, into: &score)
        requestMascotPlay(NotchMascotIslandPlay(kind: .door(door), beats: score.beats))
    }

    private func finishMascotIslandPlay(_ play: NotchMascotIslandPlay) {
        NotchMascotRPG.applyOutcome(of: play)
    }

    private func startMascotIslandPlay(_ play: NotchMascotIslandPlay, solo: Bool = false) {
        mascotFriendEchoWork?.cancel(); mascotFriendEchoWork = nil
        mascotIslandPlaying = true
        mascotIslandSolo = solo
        if !solo {
            // A shifter takes the other's figure while they play.
            NotchMascotDisguise.beginForPair(leader: NotchMascotSupport.undisguisedLook(),
                                             friend: NotchMascotSupport.desktopFriend())
            mascotIslandPlaysRecent = Array((mascotIslandPlaysRecent + [play.kind]).suffix(NotchMascotIslandPlay.memory))
        }
        // Under Reduce Motion they still act it out, but nothing flies.
        let moves = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        for beat in play.beats {
            let work = DispatchWorkItem { [weak self] in self?.playMascotIslandBeat(beat, moves: moves) }
            mascotIslandPlayWork.append(work)
            DispatchQueue.main.asyncAfter(deadline: .now() + beat.at, execute: work)
        }
        let end = DispatchWorkItem { [weak self] in
            self?.finishMascotIslandPlay(play)
            self?.endMascotIslandPlay()
        }
        mascotIslandPlayWork.append(end)
        DispatchQueue.main.asyncAfter(deadline: .now() + play.length, execute: end)
    }

    private func playMascotIslandBeat(_ beat: NotchMascotIslandPlay.Beat, moves: Bool) {
        guard mascotIslandPlaying else { return }
        // Something took the island over: the play stops where it is.
        guard mascotIslandSolo ? mascotItemUseFits : mascotIslandPlayFits else { endMascotIslandPlay(); return }
        let now = CACurrentMediaTime()
        // Its later cues wait with the play, so a play that ends takes them along.
        let leaderOnLeft = NotchMascotSupport.side() == .left
        // Heard about where the island is across the displays.
        let island = NotchMascotSoundMap.pan(screenX: geometry.screen.midX, across: NSScreen.screens.map(\.frame))
        for cue in NotchMascotSoundMap.cues(for: beat) {
            let pan = NotchMascotSoundMap.pan(NotchMascotSoundMap.islandPan(onLeader: cue.onLeader, leaderOnLeft: leaderOnLeft),
                                              about: island)
            guard cue.delay > 0 else { NotchMascotSound.play(cue.effect, pan: pan); continue }
            let work = DispatchWorkItem { NotchMascotSound.play(cue.effect, pan: pan) }
            mascotIslandPlayWork.append(work)
            DispatchQueue.main.asyncAfter(deadline: .now() + cue.delay, execute: work)
        }
        if let reaction = beat.leader {
            mascotReaction = NotchMascotReactionEvent(id: UUID(), reaction: reaction, start: now)
        }
        if let reaction = beat.friend {
            mascotFriendReaction = NotchMascotReactionEvent(id: UUID(), reaction: reaction, start: now)
        }
        if moves, let flight = beat.flight {
            let event = NotchMascotIslandFlightEvent(id: UUID(), flight: flight, start: now)
            mascotIslandFlight = event
            DispatchQueue.main.asyncAfter(deadline: .now() + flight.duration + 0.1) { [weak self] in
                if self?.mascotIslandFlight?.id == event.id { self?.mascotIslandFlight = nil }
            }
        }
        if moves, let burst = beat.burst {
            let event = NotchMascotIslandBurstEvent(id: UUID(), burst: burst, start: now)
            mascotIslandBurst = event
            DispatchQueue.main.asyncAfter(deadline: .now() + burst.duration + 0.1) { [weak self] in
                if self?.mascotIslandBurst?.id == event.id { self?.mascotIslandBurst = nil }
            }
        }
        if moves, let marker = beat.marker {
            let event = NotchMascotIslandMarkerEvent(id: UUID(), marker: marker, start: now)
            mascotIslandMarker = event
            DispatchQueue.main.asyncAfter(deadline: .now() + NotchMascotIslandPlay.markerLength + 0.1) { [weak self] in
                if self?.mascotIslandMarker?.id == event.id { self?.mascotIslandMarker = nil }
            }
        }
    }

    private func endMascotIslandPlay() {
        mascotIslandPlayWork.forEach { $0.cancel() }
        mascotIslandPlayWork.removeAll()
        if mascotIslandPlaying, !mascotIslandSolo { lastMascotIslandPlay = CACurrentMediaTime() }
        if !mascotIslandSolo { NotchMascotDisguise.end() }
        mascotIslandPlaying = false
        mascotIslandSolo = false
        if mascotTuckDeferred {
            mascotTuckDeferred = false
            if mascotHidesAtSync == true, !mascotTucked { scheduleMascotTuck(after: NotchMascotSupport.hideDelay) }
        }
        if mascotIslandFlight != nil { mascotIslandFlight = nil }
        if mascotIslandBurst != nil { mascotIslandBurst = nil }
        if mascotIslandMarker != nil { mascotIslandMarker = nil }
    }

    /// Back from the desktop: it hops out from behind the camera to its place,
    /// wearing `homecoming` until it lands, unless it hides in the island or
    /// the island has no room for it just then.
    private func mascotCameHome(_ homecoming: NotchMascotMood) {
        guard mascotOnDesktop else { return }
        mascotGang.wentIn()
        // A friend that came along on its walk follows it in.
        mascotFriendWork?.cancel(); mascotFriendWork = nil
        // ... and so does one pulled out on its own: it is not left out there alone.
        if mascotFriendTagsAlong || mascotFriendOut { mascotFriend.goHome() }
        let home: NotchMascotVisit? = {
            guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, NotchMascotSupport.isEnabled(),
                  !mascotTucked, idleContent == .none, compactActivity == nil, canHostMascotVisit(returning: true)
            else { return nil }
            return NotchMascotVisit(id: UUID(), kind: .home, greeting: homecoming, start: CACurrentMediaTime())
        }()
        mutatePresentation {
            mascotOnDesktop = false
            if let home { mascotVisit = home }
        }
        noteMascotStirred()
        if running, NotchMascotSupport.visits(), home == nil {
            scheduleMascotVisit(after: NotchMascotSupport.nextVisitDelay())
        }
        guard let home else { return }
        mascotVisitWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.endMascotVisit() }
        mascotVisitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + home.duration + 0.1, execute: work)
    }

    /// Out on the desktop, it keeps the look and the face the island would
    /// give it, and so does its friend; a friend no longer picked goes in.
    private func syncMascotDesktop() {
        let friend = NotchMascotSupport.desktopFriend()
        let newlyPicked = friend != nil && friend?.style != mascotFriendPicked
        mascotFriendPicked = friend?.style
        if mascotFriendOut {
            if let friend {
                mascotFriend.configure(look: friend, mood: mascotRestingMood)
            } else {
                mascotFriend.goHome()
            }
        }
        // Out there, they bob along to the music.
        if mascotOnDesktop || mascotFriendOut {
            let dancing = NowPlayingService.shared.playback?.isPlaying == true
                && UserDefaults.standard.bool(forKey: DefaultsKey.notchMascotDances)
            mascotGang.syncMusic(dancing: dancing)
        }
        guard mascotOnDesktop else { return }
        mascotDesktop.configure(look: NotchMascotSupport.look(), mood: mascotRestingMood)
        // A friend picked while it is out joins it, unless the island keeps
        // a place where the friend waits to be pulled out.
        if newlyPicked, !mascotFriendOut, mascotFriendWork == nil,
           NotchMascotRoam.friendComesAlong(grabbed: true, friendRestsInIsland: mascotFriendRests(on: geometry)) {
            scheduleMascotFriend(after: NotchMascotRoam.friendDelay)
        }
    }

    /// The companion leaves the island for the Command Bar's drop, and comes
    /// back to rest once the drop has risen into it again. Back from a drop
    /// it saw rise, it hops out from behind the camera to its place,
    /// wearing `homecoming` until it lands, unless it hides in the island.
    func setMascotInBar(_ away: Bool, homecoming: NotchMascotMood? = nil) {
        guard away != mascotInBar else { return }
        if away, mascotVisit != nil { endMascotVisit() }
        let home = homecoming.flatMap { mood -> NotchMascotVisit? in
            guard !away, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, NotchMascotSupport.isEnabled(),
                  !mascotTucked, idleContent == .none, compactActivity == nil, canHostMascotVisit(returning: true)
            else { return nil }
            return NotchMascotVisit(id: UUID(), kind: .home, greeting: mood, start: CACurrentMediaTime())
        }
        mutatePresentation {
            mascotInBar = away
            if let home { mascotVisit = home }
        }
        guard let home else { return }
        mascotVisitWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.endMascotVisit() }
        mascotVisitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + home.duration + 0.1, execute: work)
    }

    /// The companion moved to the camera's other side in Settings: from where
    /// it rested it goes behind the camera, across, and out on the new side.
    func registerCoverProbe(_ view: NotchCoverProbeView, role: NotchCoverProbe.Role) {
        switch role {
        case .strip: stripCoverProbe = view
        case .page: pageCoverProbe = view
        }
    }

    /// Where the closed strip's cover is on screen as the island opens onto
    /// the music page, with its corner. Nil when nothing flies: no song, no
    /// strip in view, another page, or Reduce Motion.
    private func coverFlightStart(destination: NotchModule, appPanel: Bool, sections: Bool,
                                  metric: MetricDetailKind?) -> (frame: CGRect, radius: CGFloat)? {
        endCoverFlight()
        let music = NowPlayingService.shared
        guard !expanded, compactMusicIsVisible, destination == .music, !appPanel, !sections, metric == nil,
              music.artworkImage != nil, music.playback != nil,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let frame = stripCoverProbe?.screenFrame else { return nil }
        let geometry = compactActivityGeometry
        return (frame, min(NotchMusicStripLayout.coverSide(geometry) / 2, geometry.compactMusicArtworkRadius))
    }

    /// The page's artwork stays out of sight from the first frame; the copy
    /// sets off once the page has laid out, a pass or two later.
    private func flyCover(from start: (frame: CGRect, radius: CGFloat)) {
        guard let artwork = NowPlayingService.shared.artworkImage else { return }
        // Lifted as the page draws it, so the hand-over shows no step.
        var lifted = artwork
        MainActor.assumeIsolated { lifted = NotchArtworkLift.image(for: artwork) }
        guard let image = lifted.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        coverFlightGeneration += 1
        let generation = coverFlightGeneration
        NotchCoverFlightState.shared.inFlight = true
        func attempt(_ remaining: Int) {
            DispatchQueue.main.async { [weak self] in
                guard let self, generation == self.coverFlightGeneration else { return }
                guard self.expanded, self.selected == .music, let end = self.pageCoverProbe?.screenFrame else {
                    if remaining > 0, self.expanded { attempt(remaining - 1) } else { self.endCoverFlight() }
                    return
                }
                let playing = NowPlayingService.shared.playback?.isPlaying == true
                let side = min(end.width, end.height)
                let flew = self.windowHost?.bridgeCover(
                    image, from: start.frame, fromRadius: start.radius, to: end,
                    toRadius: NotchCoverFlight.pageRadius(side: side),
                    toScale: playing ? 1 : NotchCoverFlight.pausedScale) { [weak self] in
                        guard let self, generation == self.coverFlightGeneration else { return }
                        NotchCoverFlightState.shared.inFlight = false
                    } ?? false
                if !flew { self.endCoverFlight() }
            }
        }
        attempt(2)
    }

    /// Anything on its way stops, and the page's own artwork shows.
    private func endCoverFlight() {
        coverFlightGeneration += 1
        windowHost?.endCoverBridge()
        if NotchCoverFlightState.shared.inFlight { NotchCoverFlightState.shared.inFlight = false }
    }

    /// Where the companion stands beside the camera if the island opens or
    /// closes around it now: its centre's offset from the camera's, before
    /// the change. Nil when it is not standing there, as on a visit.
    func mascotBridgeStart(opening: Bool) -> CGFloat? {
        // Only where it shows: a notice, a peek, the drop hint or an island
        // hidden until hover draws no companion to keep.
        guard mascotVisit == nil, geometry.isNotched, !geometry.floats,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              opening ? !expanded && mascotRestsInView && canHostMascotVisit() : expanded && mascotResidentShows
        else { return nil }
        let from = opening ? mascotClosedOffset : mascotOpenOffset
        mascotBridgeLift = opening ? mascotClosedTrack.hop(0.22)
            : mascotResidentTrack(surfaceWidth: expandedSize.width).hop(0.22)
        // In its own layer before the island changes, which redraws the
        // window at once: shown only afterwards, it was gone for two frames.
        endMascotBridgeNow()
        showMascotBridge(from: from, to: from, duration: 0)
        mascotBridgeTarget = opening ? .resident : .rest
        if !mascotBridging { mascotBridging = true }
        return from
    }

    /// Opened or closed around it, it stays in its place, sliding the little
    /// way to where the island keeps it now, while the page or the strip
    /// fades in and settles; then they show it again. Without a place for
    /// it after the change, it goes with the content as before.
    func bridgeMascot(from: CGFloat, opening: Bool) {
        // Closed, it shows again only with nothing over the resting island.
        guard opening ? mascotResidentShows : mascotRestsInView && canHostMascotVisit() else {
            mascotBridging = false
            windowHost?.endMascotBridge()
            return
        }
        // As long as the content takes to arrive: a reveal or a dismissal.
        let duration: TimeInterval = opening ? 0.45 : 0.4
        showMascotBridge(from: from, to: opening ? mascotOpenOffset : mascotClosedOffset, duration: duration)
        scheduleMascotBridgeEnd(after: duration)
    }

    /// A notice that carries the companion arrives while it rests in view:
    /// it stays in sight and steps into the notice, from beside the camera
    /// to the notice's end, a little smaller, as the notice comes in. Its
    /// centre's offset from the camera's before, nil when it is not there.
    func mascotNoticeBridgeStart(for incoming: NotchNotice) -> CGFloat? {
        // Another notice in place of the one it stepped into ends its step.
        if mascotBridging, notice != nil { endMascotBridgeNow() }
        guard incoming.mascot != nil, notice == nil, noticeCanPresent, mascotVisit == nil,
              NotchMascotSupport.isEnabled(), geometry.isNotched, !geometry.floats,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              mascotRestsInView, canHostMascotVisit() else { return nil }
        endMascotBridgeNow()
        let from = mascotClosedOffset
        showMascotBridge(from: from, to: from, duration: 0)
        mascotBridgeTarget = MascotBridgeTarget.notice(incoming)
        mascotBridging = true
        return from
    }

    func bridgeMascotIntoNotice(_ shown: NotchNotice, from: CGFloat) {
        guard notice == shown, let reaction = shown.mascot else { endMascotBridgeNow(); return }
        let scale = mascotNoticeScale
        // As long as the notice takes to come in.
        let duration: TimeInterval = 0.45
        showMascotBridge(from: from, to: shown.mascotOffset(in: geometry), duration: duration, scale: (1, scale),
                         trailsGrowth: true)
        // On the way it plays the notice's reaction, in step with the notice's own.
        if NotchMascotSupport.reacts() {
            windowHost?.reactMascotBridge(NotchMascotReactionEvent(id: UUID(), reaction: reaction,
                                                                   start: CACurrentMediaTime()),
                                          lift: NotchMascotSupport.noticeSize * 0.32 / scale)
        }
        scheduleMascotBridgeEnd(after: duration)
    }

    /// The notice it stood in leaves while it rests in view: it steps back
    /// out to its place beside the camera, growing to its size there. Its
    /// centre's offset in the notice, nil when it was not in one.
    func mascotNoticeBridgeBackStart(from ending: NotchNotice?) -> CGFloat? {
        guard let ending, ending.mascot != nil, NotchMascotSupport.isEnabled(), mascotVisit == nil,
              geometry.isNotched, !geometry.floats, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              mascotRestsInView else { return nil }
        // Where the notice draws it, before the notice starts to leave.
        endMascotBridgeNow()
        let from = ending.mascotOffset(in: geometry)
        let scale = mascotNoticeScale
        showMascotBridge(from: from, to: from, duration: 0, scale: (scale, scale))
        mascotBridgeTarget = .rest
        mascotBridging = true
        return from
    }

    func bridgeMascotHome(from: CGFloat) {
        // Only with nothing over the resting island once the notice is gone.
        guard mascotRestsInView, canHostMascotVisit() else { endMascotBridgeNow(); return }
        // The notice fades out, and the resting island back in, meanwhile.
        let duration: TimeInterval = 0.45
        // A little hop home, over the notice's words as they fade.
        showMascotBridge(from: from, to: mascotClosedOffset, duration: duration, scale: (mascotNoticeScale, 1),
                         hop: mascotClosedTrack.hop(0.22))
        scheduleMascotBridgeEnd(after: duration)
    }

    /// How much smaller a notice draws it than its resting place does.
    private var mascotNoticeScale: CGFloat {
        NotchMascotSupport.noticeSize / NotchMascotSupport.size(stripHeight: geometry.stripHeight, floats: false)
    }

    private func showMascotBridge(from: CGFloat, to: CGFloat, duration: TimeInterval,
                                  scale: (from: CGFloat, to: CGFloat) = (1, 1), trailsGrowth: Bool = false,
                                  hop: CGFloat = 0) {
        windowHost?.bridgeMascot(look: NotchMascotSupport.look(),
                                 size: NotchMascotSupport.size(stripHeight: geometry.stripHeight, floats: false),
                                 mood: mascotRestingMood, from: from, to: to,
                                 baseline: geometry.stripHeight / 2 + 0.5, duration: duration, scale: scale,
                                 trailsGrowth: trailsGrowth, hop: hop)
    }

    /// Once the content it stood in for has come in: the strip, page or
    /// notice beneath shows it again, and a frame later the stand-in goes.
    private func scheduleMascotBridgeEnd(after duration: TimeInterval) {
        mascotBridgeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.mascotBridgeWork = nil
            self.mascotBridging = false
            self.mascotBridgeTarget = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self, !self.mascotBridging else { return }
                self.windowHost?.endMascotBridge()
            }
        }
        mascotBridgeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    /// A step under way ends at once, the companion back where it is drawn.
    private func endMascotBridgeNow(fading: Bool = false) {
        mascotBridgeWork?.cancel(); mascotBridgeWork = nil
        mascotBridgeTarget = nil
        if mascotBridging { mascotBridging = false }
        windowHost?.endMascotBridge(fading: fading)
    }

    /// Whether what the stand-in is headed for still draws the companion.
    private var mascotBridgeTargetShows: Bool {
        switch mascotBridgeTarget {
        case .some(.rest): return mascotRestsInView && canHostMascotVisit()
        case .some(.resident): return mascotResidentShows
        case .some(.notice(let shown)): return notice == shown && !noticeExpanded && noticeCanPresent
        case .none: return true
        }
    }

    /// Where it rests in the closed island.
    private var mascotClosedTrack: NotchMascotTrack {
        NotchMascotSupport.track(stripWidth: geometry.collapsed.width, stripHeight: geometry.stripHeight,
                                 wing: geometry.restingWingWidth, cameraWidth: geometry.cameraWidth,
                                 floats: false, bodyHeight: geometry.stripBodyHeight, side: mascotSide)
    }

    /// Its centre's offset from the camera's where it rests closed.
    private var mascotClosedOffset: CGFloat { mascotClosedTrack.rest - geometry.collapsed.width / 2 }

    /// ... and where the open island keeps it.
    private var mascotOpenOffset: CGFloat {
        let width = expandedSize.width
        return mascotResidentTrack(surfaceWidth: width).rest - width / 2
    }

    private func syncMascotSide() {
        let side = NotchMascotSupport.side()
        let previous = mascotSideAtSync
        // A visit under way finishes on the side it set out on, or its path
        // would turn around mid-way; the side chosen since follows once it
        // is over.
        guard previous == nil || mascotVisit == nil else { return }
        mascotSideAtSync = side
        // Across, behind the camera, closed or where the open island keeps it.
        guard let previous, previous != side, !geometry.floats,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              mascotResidentShows || (mascotRestsInView && canHostMascotVisit()) else { return }
        let cross = NotchMascotVisit(id: UUID(), kind: .cross, greeting: .wink, start: CACurrentMediaTime())
        mutatePresentation { mascotVisit = cross }
        mascotVisitWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.endMascotVisit() }
        mascotVisitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + cross.duration + 0.1, execute: work)
    }

    /// Keep Awake starting or ending. Checked as the island refreshes too: a
    /// timed session sets its end first, and the refresh for that can draw
    /// the session's strip before word of the session itself arrives, too
    /// late for the companion to stay and react where it rested.
    fileprivate func syncMascotKeepAwake() {
        let active = KeepAwakeManager.shared.isActive
        let saw = mascotSawKeepAwake
        // Noted first: the reaction refreshes the island, which looks again.
        mascotSawKeepAwake = active
        // The value it starts with is no news.
        guard let saw, saw != active, NotchMascotSupport.isEnabled() else { return }
        objectWillChange.send()
        reactMascot(active ? .perk : .yawn)
    }

    /// An AI agent getting to work where the companion rests: it stays in its
    /// wing with a ready face as the agent's strip takes its place, then
    /// goes behind the camera and leaves the agent's mark there. Checked as
    /// the island refreshes, before that strip is drawn, at most once in a
    /// while.
    fileprivate func syncMascotAgents() {
        // Agents already at work when the app opens are no news: their logs
        // are read after the island first shows.
        guard AgentUsageService.shared.snapshot.loaded else { return }
        let working = hasAgentActivity
        let saw = mascotSawAgents
        mascotSawAgents = working
        guard saw == false, working, mascotRestedInView, NotchMascotSupport.reacts() else { return }
        let now = CACurrentMediaTime()
        guard now - lastMascotAgentStart > NotchMascotSupport.agentStartInterval else { return }
        lastMascotAgentStart = now
        reactMascot(.ready, patience: 1)
    }

    /// The event the island counted down to begins: the companion bounces,
    /// beside its time left or where it rests.
    fileprivate func syncMascotCalendar() {
        let countdown = NotchCalendarService.shared.countdown
        defer { mascotSawCountdown = countdown }
        guard NotchMascotSupport.eventBegan(from: mascotSawCountdown, to: countdown, at: Date()) else { return }
        reactMascot(.bounce)
    }

    /// Music started: once the song's strip has settled, the companion comes
    /// out to bob along, if the music still plays, at most once in a while.
    fileprivate func mascotHearsMusic() {
        let now = CACurrentMediaTime()
        guard NotchMascotSupport.reacts(), now - lastMascotGroove > NotchMascotSupport.grooveInterval else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + NotchMascotSupport.grooveDelay) { [weak self] in
            guard NowPlayingService.shared.playback?.isPlaying == true else { return }
            self?.reactMascot(.groove, patience: 3)
        }
    }

    /// Something happened the companion can react to. It plays where it
    /// rests, or out from behind the camera over whatever the closed island
    /// shows, now or as soon as the island closes again, if it does soon
    /// enough, and never twice in a row.
    /// `delay` holds it back a moment, so a reaction asked for right after
    /// takes its place, as a command's own does the Command Bar's cheer.
    func reactMascot(_ reaction: NotchMascotReaction, patience: TimeInterval = NotchMascotReactionGate.patience,
                     after delay: TimeInterval = 0, countsAsMoment: Bool = true) {
        guard NotchMascotSupport.reacts() else { return }
        // Something that happened comes before a game between the two.
        if mascotIslandPlaying { endMascotIslandPlay() }
        // Something it reacted to is a moment shared; its own celebrations are not.
        if countsAsMoment { NotchMascotBondStore.shared.record(.moment) }
        // A friend out on the desktop answers it there, a moment later.
        mascotGang.echo(reaction)
        // Out on the desktop, it plays it where it stands.
        if mascotOnDesktop {
            if mascotReactionGate.admits(reaction, at: CACurrentMediaTime()) { mascotDesktop.react(reaction) }
            return
        }
        // A notice on screen that shows the companion plays it there already.
        if notice?.mascot == reaction, noticeCanPresent {
            _ = mascotReactionGate.admits(reaction, at: CACurrentMediaTime())
            return
        }
        let now = CACurrentMediaTime()
        pendingMascotReaction = (reaction, now + delay + patience, now + delay)
        flushMascotReaction()
    }

    /// The magic word: the companion comes out if it is not, and the next
    /// rare encounter in turn passes it by, whatever the hour.
    func summonMascotEncounter() {
        guard NotchMascotSupport.isEnabled() else { return }
        let wasOut = mascotOnDesktop
        if !wasOut { beginMascotDesktop(grabbedAt: nil) }
        DispatchQueue.main.asyncAfter(deadline: .now() + (wasOut ? 0.4 : 2.8)) { [weak self] in
            guard let self, self.mascotOnDesktop else { return }
            let all = NotchMascotEncounter.allCases
            for step in 0..<all.count {
                let encounter = all[(self.nextSummonedEncounter + step) % all.count]
                if self.mascotDesktop.meet(encounter) {
                    self.nextSummonedEncounter = (self.nextSummonedEncounter + step + 1) % all.count
                    return
                }
            }
        }
    }
    /// A cheat typed anywhere. The magic words bring what they bring; every
    /// other one is a show the companions out on the desktop put on, the
    /// companion hopping out for it first where it may roam. Kept in the
    /// island, it celebrates there, three times over.
    func playMascotCheat(_ cheat: NotchMascotCheat) {
        guard NotchMascotSupport.isEnabled() else { return }
        let shows = NotchMascotCheatShows.shared
        switch cheat {
        case .xyzzy:
            summonMascotEncounter()
            shows.shake(mascotCheatCast)
            return
        case .plugh:
            previewMascotOccasion()
            shows.shake(mascotCheatCast)
            return
        case .chainreaction:
            shows.shake(mascotCheatCast)
            if mascotOnDesktop {
                NotificationCenter.default.post(name: .notchMascotChainNow, object: nil)
            } else if !startMascotIslandChain(), NotchMascotCheatShows.movesFreely {
                // Nothing to throw in the island: out they come, and the gang throws.
                beginMascotDesktop(grabbedAt: nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                    NotificationCenter.default.post(name: .notchMascotChainNow, object: nil)
                }
            }
            return
        case .party:
            NotificationCenter.default.post(name: .notchMascotSummonGang, object: nil)
        case .motherlode:
            // The gold its banner promises, outside the day's share of luck.
            NotchMascotRPG.collect(gold: NotchMascotCheat.motherlodeGold)
        default:
            break
        }
        let wasOut = mascotOnDesktop
        if !wasOut, NotchMascotCheatShows.movesFreely { beginMascotDesktop(grabbedAt: nil) }
        if !mascotOnDesktop {
            for (index, reaction) in [NotchMascotReaction.celebrate, .bounce, .celebrate].enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(index) * 1.6) { [weak self] in
                    self?.reactMascot(reaction, countsAsMoment: false)
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (wasOut || !mascotOnDesktop ? 0.25 : 2.6)) { [weak self] in
            guard let self else { return }
            shows.play(cheat, cast: self.mascotCheatCast)
        }
    }
    /// The companions out on the desktop now, guests too: the cast of a cheat's show.
    private var mascotCheatCast: [NotchMascotDesktop] { mascotGang.out }

    /// Hands a waiting reaction to the companion once the closed island shows
    /// with room for it, and no visit is under way. A countdown it watches
    /// ends once the timer's strip is no longer the one the island shows.
    fileprivate func flushMascotReaction() {
        if mascotVisit?.kind.watchesTimer == true, compactActivity != .timer {
            endMascotCountdown(retreating: false)
        }
        guard let pending = pendingMascotReaction else { return }
        let now = CACurrentMediaTime()
        guard now <= pending.deadline, NotchMascotSupport.reacts() else { pendingMascotReaction = nil; return }
        guard now >= pending.notBefore else {
            mascotReactionFlushWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.mascotReactionFlushWork = nil
                self?.flushMascotReaction()
            }
            mascotReactionFlushWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + (pending.notBefore - now), execute: work)
            return
        }
        guard mascotVisit == nil, mascotResidentShows || canHostMascotVisit() else { return }
        // Back at rest as the activity that held its place leaves, it
        // crossfades in there first, and a hop played at once would be half
        // seen over the strip going away: the reaction waits until the island
        // draws it at rest and the crossfade is over.
        if mascotRestsInView, !mascotResidentShows, !mascotBridging {
            guard mascotRestedInView else { return }
            let shows = mascotBackAtRest + NotchMascotMotion.restCrossfade
            if now < shows {
                pendingMascotReaction = (pending.reaction, max(pending.deadline, shows + 0.5), shows)
                flushMascotReaction()
                return
            }
        }
        pendingMascotReaction = nil
        guard mascotReactionGate.admits(pending.reaction, at: now) else { return }
        // Its wait for the next song counts from a groove it played, not one
        // that never came, as when music started right after another reaction.
        if pending.reaction == .groove { lastMascotGroove = now }
        // Open, it plays where the island keeps it beside the camera. An
        // activity that has just taken its place finds it still there.
        if mascotResidentShows || mascotRestsInView {
            let event = NotchMascotReactionEvent(id: UUID(), reaction: pending.reaction, start: now)
            mascotReaction = event
            // Standing in the window's own layer as the island opens or
            // closes, it plays the reaction there too, in step with the one
            // the page or the strip shows once the island settles.
            if mascotBridging { windowHost?.reactMascotBridge(event, lift: mascotBridgeLift) }
        } else {
            beginMascotCameo(pending.reaction, lingering: mascotJustRested && compactActivity != nil)
        }
    }

    /// The last seconds of a countdown the closed island shows: the companion
    /// comes out over the timer's mark and watches the reading run out. A
    /// capsule has no camera to come from, so it stays as it is.
    func watchMascotCountdown(remaining: TimeInterval) {
        guard NotchMascotSupport.reacts(), remaining > 1, mascotVisit == nil, compactActivity == .timer,
              !geometry.floats, canHostMascotVisit() else { return }
        let watch = NotchMascotVisit(id: UUID(), kind: .countdown(remaining), greeting: .idle,
                                     start: CACurrentMediaTime())
        setMascotVisit(watch)
        mascotVisitWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.endMascotVisit() }
        mascotVisitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + watch.duration, execute: work)
    }

    /// The countdown it watches ran out, stopped or went away. Paused, with
    /// its strip still there, it goes back behind the camera; otherwise the
    /// strip that held it is gone and so is it.
    func endMascotCountdown(retreating: Bool) {
        guard let visit = mascotVisit, case .countdown = visit.kind else { return }
        guard retreating, compactActivity == .timer, !geometry.floats else { endMascotVisit(); return }
        let retreat = NotchMascotVisit(id: UUID(), kind: .retreat, greeting: .idle, start: CACurrentMediaTime())
        setMascotVisit(retreat)
        mascotVisitWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.endMascotVisit() }
        mascotVisitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + retreat.duration, execute: work)
    }

    /// Over what the closed island shows, the companion comes out from behind
    /// the camera, plays `reaction` where it would rest, and goes back.
    private func beginMascotCameo(_ reaction: NotchMascotReaction, lingering: Bool = false) {
        let cameo = NotchMascotVisit(id: UUID(), kind: lingering ? .linger(reaction) : .cameo(reaction), greeting: .idle,
                                     start: CACurrentMediaTime())
        setMascotVisit(cameo)
        mascotVisitWork?.cancel()
        // Its last frame puts it behind the camera, and what it covered comes back.
        let work = DispatchWorkItem { [weak self] in self?.endMascotVisit() }
        mascotVisitWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + cameo.duration, execute: work)
    }

    /// A visit starting or ending changes no shape, so what it walks over
    /// steps aside and comes back with its strip's short fade.
    private func setMascotVisit(_ visit: NotchMascotVisit?) {
        mascotStepBackWork?.cancel(); mascotStepBackWork = nil
        mascotVisit = visit
        mascotStepsAside = visit != nil
        refreshPresentation()
        // A cameo hands the strip back on its way home, timed from the
        // visit's own start, which its drawing follows.
        guard let visit, let handBack = NotchMascotMotion.handBack(of: visit.kind, floats: geometry.floats) else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.mascotStepBackWork = nil
            self?.mascotStepsAside = false
        }
        mascotStepBackWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, visit.start + handBack - CACurrentMediaTime()),
                                      execute: work)
    }

    /// Puts `window` just under the island's, so what grows out of its edge
    /// comes from behind it, and what rises into it goes behind it.
    func orderBelowIsland(_ window: NSWindow) {
        guard let panel, panel.isVisible else { window.orderFrontRegardless(); return }
        window.order(.below, relativeTo: panel.windowNumber)
    }

    /// The bar closed itself, and the island closes with it.
    func dismissCommandBar() {
        guard showingCommandBar else { return }
        collapse()
    }

    /// The island closed around the bar, from a click away or a page opened
    /// in its place, and the bar closes too.
    fileprivate func commandBarDidClose() {
        commandBarHeight = nil
        measuredCommandBarHeight = nil
        CommandBarService.shared.islandDidClose()
    }

    func updateCommandBarHeight(_ height: CGFloat) {
        guard showingCommandBar, height.isFinite, height > 0 else { return }
        let measured = ceil(height)
        guard (measuredCommandBarHeight ?? commandBarHeight) != measured else { return }
        let waiting = measuredCommandBarHeight != nil
        measuredCommandBarHeight = measured
        guard !waiting else { return }
        // SwiftUI measures the bar while it draws the rows, and a resize asked
        // for here reaches the screen only with them, tens of milliseconds
        // later: the opening island then jumped back to where it had been.
        // On the next turn of the main loop the resize goes out at once.
        DispatchQueue.main.async { [weak self] in
            guard let self, let measured = self.measuredCommandBarHeight else { return }
            self.measuredCommandBarHeight = nil
            guard self.showingCommandBar, self.commandBarHeight != measured else { return }
            self.commandBarHeight = measured
            self.refreshPresentation()
        }
    }
}

// MARK: Alarms

extension NotchService {
    /// The companion and everyone out with it, for an alarm or for sending
    /// the guests home; nil while the island is stopped or the companion off.
    var mascotAlarmCast: (lead: NotchMascotDesktop, gang: NotchMascotGang)? {
        guard running, panel != nil, NotchMascotSupport.isEnabled() else { return nil }
        return (mascotDesktop, mascotGang)
    }

    /// Brings the companion out onto the desktop on its own, as an alarm
    /// does; false when it may not go there.
    @discardableResult
    func bringMascotOutForAlarm() -> Bool {
        guard mascotAlarmCast != nil, NotchMascotSupport.roamsDesktop() else { return false }
        if !mascotOnDesktop { beginMascotDesktop(grabbedAt: nil) }
        return mascotOnDesktop
    }

    /// Where the companion rests in the closed island, its centre on screen
    /// and its size, and the top of that screen; nil while it is out or the
    /// island is stopped.
    var mascotAlarmRest: (center: CGPoint, size: CGFloat, screenTop: CGFloat)? {
        guard mascotAlarmCast != nil, !mascotOnDesktop else { return nil }
        let rest = mascotRestScreenPoint
        return (rest.center, rest.size, geometry.screen.maxY)
    }
}

extension NSScreen {
    var notchDisplayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}
