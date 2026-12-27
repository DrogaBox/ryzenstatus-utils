// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import QuartzCore

/// A drag that began on the companion resting in the closed island, in
/// screen points.
enum NotchMascotGrab {
    case began(CGPoint)
    case moved(CGPoint)
    case ended(CGPoint)
}

/// The companion out on the desktop, in a small window of its own that moves
/// with it. It walks along the bottom of the screen, stands, looks about and
/// dozes; its eyes find the pointer when it comes near. A click pats it, a
/// drag carries it, a fling throws it to fall and bounce, and a double click,
/// a drop on the island or its menu sends it home. A display link runs only
/// while it moves; standing, it costs what it costs in the island.
///
/// A friend can come out with it: a second companion of another look that
/// hops out after it, wanders on its own, walks over when the two are far
/// apart, waves when they meet and goes back in when the first one does.
final class NotchMascotDesktop: NSObject {
    /// The island's own companion, rather than the friend that comes out
    /// with it: only its walks on its own end by themselves.
    let leads: Bool
    /// Where the other companion out on the desktop stands, its feet on
    /// screen; nil when it is not out or not on the floor.
    var neighbor: (() -> CGPoint?)?
    /// It waves at the other companion, which waves back toward this point.
    var greetNeighbor: ((CGPoint) -> Void)?
    /// Standing with nothing to do, it asks whether the two play something
    /// together; true when they do, and it waits for its part.
    var invitePlay: (() -> Bool)?
    /// Pressed on, or sent home, in the middle of a play.
    var interrupted: (() -> Void)?
    /// It was patted.
    var patted: (() -> Void)?
    /// It came down or hit a side hard enough to be dizzy.
    var landedHard: (() -> Void)?
    /// Where it rests in the island now, its centre on screen, and its size
    /// there; nil when the island has no room for it.
    var restingPlace: (() -> (center: CGPoint, size: CGFloat, screenTop: CGFloat)?)?
    /// It is back in the island, and shows `homecoming` as it lands there.
    var cameHome: ((_ homecoming: NotchMascotMood) -> Void)?
    var openSettings: (() -> Void)?
    /// Opens the shop, which lives with the accessories in Settings.
    var openShop: (() -> Void)?
    /// Something rare came by it, for the other companion to see.
    var sawEncounter: ((NotchMascotEncounter) -> Void)?
    /// How many others out on the desktop would join in what passes by it:
    /// a queue at the seller's, a chase after the saucer.
    var crowd: (() -> Int)?
    /// Where what passes by stops or goes, on its floor, for the others to
    /// join it there.
    var encounterSpot: ((NotchMascotEncounter, CGPoint) -> Void)?
    /// It lost the window it stood on and falls, for the others to catch.
    var fellOffLedge: (() -> Void)?
    /// A guest's menu, which its gang keeps; nil keeps its own.
    var guestMenu: (() -> NSMenu?)?
    /// How many times its walking pace it wanders at on its own: a sleepy
    /// guest dawdles, a show-off struts.
    var gait: CGFloat = 1
    /// Where it is going across the displays, and how the floors between
    /// them take its last throw (see `NotchMascotDesktop+Displays`).
    var roaming = NotchMascotRoaming()

    var isOut = false
    /// Counts its outings, so what one scheduled stays with it.
    var outing = 0
    /// It plays with the other companion: it makes no plans of its own and
    /// its eyes leave the pointer be.
    var inPlay = false
    /// Dozing because the two nap together, rather than on its own.
    var napping = false
    /// How many times its walking pace it walks at.
    var pace: CGFloat = 1

    enum Mode: Equatable {
        case standing
        case held
        case flying
        case walking(direction: CGFloat, until: CFTimeInterval)
        case homing(from: CGPoint, to: CGPoint, began: CFTimeInterval, duration: TimeInterval, fromScale: CGFloat, toScale: CGFloat)
        /// Carried along a straight line, its feet from `from` to `to`: under
        /// a parachute, up a pipe, off on a balloon.
        case gliding(from: CGPoint, to: CGPoint, began: CFTimeInterval, duration: TimeInterval)
    }

    var panel: NSPanel?
    var stage: NotchMascotDesktopView?
    var displayLink: CADisplayLink?
    var lastTick: CFTimeInterval = 0
    var mode = Mode.standing
    var body = NotchMascotRoam.Body(position: .zero)
    var look = NotchMascotLook.standard
    /// The look as chosen for it, before any dress-up play puts its own thing on.
    var baseLook = NotchMascotLook.standard
    var mood: NotchMascotMood = .idle
    /// The thing it put on by itself while out, and when it last dug into its wardrobe.
    var dressUpItem: NotchMascotAccessory?
    var dressUpWork: DispatchWorkItem?
    var lastDressUp: CFTimeInterval = -.infinity
    var size = NotchMascotRoam.drawnSize
    var samples: [NotchMascotRoam.Sample] = []
    var grabOffset = CGVector.zero
    var press: (point: CGPoint, time: CFTimeInterval, moved: CGFloat)?
    var monitors: [Any] = []
    var screenObserver: NSObjectProtocol?
    var planWork: DispatchWorkItem?
    var excursionWork: DispatchWorkItem?
    var patFlip = false
    var lastPat: CFTimeInterval = -.infinity
    /// Pats count toward the bond as often for both companions together as
    /// for one, and the two wave at each other as often.
    static var lastPatCounted: CFTimeInterval = -.infinity
    static var lastGreeting: CFTimeInterval = -.infinity
    /// Thrown rather than dropped: it waves once it lands.
    var thrown = false
    /// Told to stay put from its menu: it does not wander off.
    var staysPut = false
    /// The pointer is near enough for it to watch.
    var watching = false
    var runDirection: CGFloat?
    var shakeTracker = NotchMascotRoam.ShakeTracker()
    var isDizzy = false
    var dizzyTimer: DispatchSourceTimer?
    var patStreak = NotchMascotPatStreak()
    /// What the cheats typed lately do to it, and until when.
    var cheat = NotchMascotCheatState()
    /// The look it wears while fused with another, over the one chosen for
    /// it; what its person picks meanwhile waits underneath.
    var fusedLook: NotchMascotLook? {
        didSet { if fusedLook != oldValue { configure(look: baseLook, mood: mood) } }
    }
    /// Out of sight inside another companion while the two are fused.
    var fusedAway = false
    /// The fusion's entry for its menu, which its gang keeps.
    var fusionMenu: (() -> NSMenuItem?)?
    /// A press on it while fused: true when the fusion took it as a cue for
    /// a move, rather than a reason to split.
    var fusedTap: (() -> Bool)?

    /// The window it stands on, and where that window was when last seen.
    var perch: (window: CGWindowID, frame: CGRect)?
    /// The tops of the other apps' windows, and where those windows were,
    /// as last read.
    var ledges: [NotchMascotLedges.Ledge] = []
    var windowFrames: [CGWindowID: CGRect] = [:]
    var ledgesRead: CFTimeInterval = -.infinity
    /// Watches the window it stands on, or the windows that pass by.
    var watchTimer: DispatchSourceTimer?
    var watchInterval = 0
    /// The mouse button is held down in another app, as when a window is dragged.
    var buttonHeld = false
    var appObserver: NSObjectProtocol?
    var lastAppReaction: CFTimeInterval = -.infinity
    var lastHitch: CFTimeInterval = -.infinity
    /// The window under it is being dragged, and when it last moved.
    var riding = false
    var rideMoved: CFTimeInterval = -.infinity
    /// On its way up onto a window, and the leap waiting to go.
    var leaping = false
    var climbWork: DispatchWorkItem?
    /// Walking to the end of the window it stands on to jump off.
    var leavesLedge = false
    /// Hidden behind the window it stands on, this far below its top edge.
    var peekDepth: CGFloat = 0
    var peekTimer: DispatchSourceTimer?
    var peekWork: DispatchWorkItem?
    var clipped = false
    var swayTimer: DispatchSourceTimer?
    /// Doing its thing with what it wears, the steps of it waiting, and
    /// the clear window over the screen they fly across.
    var usingItem = false
    var itemWork: [DispatchWorkItem] = []
    var itemStage: NotchMascotPlayStage?
    var lastItemUse: CFTimeInterval = -.infinity
    /// When the thing it wears last left a mark behind it as it walked.
    var lastTrail: CFTimeInterval = -.infinity
    /// What the thing it wears does to how it goes about.
    var trait: NotchMascotItemTrait { NotchMascotItemTrait.of(look.accessory) }
    /// What it wears is gone a while: eaten, drunk or in its face.
    var itemHidden = false
    var hideWork: DispatchWorkItem?
    /// How many times its size it is: more than one while the mushroom lasts.
    var growth: CGFloat = 1
    var growWork: DispatchWorkItem?
    var dozeWork: DispatchWorkItem?
    /// Something rare passing by, what it does about it, and the clear
    /// window over the screen it passes on.
    var inEncounter = false
    var encounterWork: [DispatchWorkItem] = []
    var encounterStage: NotchMascotPlayStage?
    /// How long what passes by stays on screen, when longer than it minds it.
    var visitorsLeave: TimeInterval = 0
    // Occasions of its own: cravings, games, the Mac's and the calendar's.
    var occasion: Occasion?
    var occasionWork: [DispatchWorkItem] = []
    var occasionStage: NotchMascotPlayStage?
    var lastCraving: CFTimeInterval = -.infinity
    var lastFishing: CFTimeInterval = -.infinity
    var lastSolo: CFTimeInterval = -.infinity
    /// The last time it was played with, for hide and seek when bored.
    var lastTouched = CACurrentMediaTime()
    var tickles = NotchMascotTickleTracker()
    var lastBounce: CFTimeInterval = -.infinity
    var bounces = 0
    /// In the air since the user let go of it, until it comes to rest.
    var dropped = false
    /// The window edge a leap is aimed at, to catch hold of if it comes up short.
    var leapTarget: (window: CGWindowID, y: CGFloat)?
    var laserTimer: DispatchSourceTimer?
    var laserDot: CALayer?
    /// The yard game under way, which it puts away as the game ends.
    var yardPlay: NotchMascotYardPlay?
    var rosinUntil: CFTimeInterval = -.infinity
    var lastPrintX: CGFloat?
    /// Its last usable area, for the moment a display change leaves no screen.
    var lastArea = CGRect(x: 0, y: 0, width: 1440, height: 900)
    var upsideDown = false
    /// What runs once a glide ends, and a face it pulls for a moment.
    var glideDone: (() -> Void)?
    var faceWork: DispatchWorkItem?
    /// One at a time, for both companions, and rare across their outings.
    static var encounterUnderWay = false
    static var lastEncounter = CACurrentMediaTime()
    static var recentEncounters: [NotchMascotEncounter] = []

    var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    /// A game picked from its menu: it moves for it even with Reduce Motion.
    var askedFor = false
    /// With Reduce Motion it does not hop or stroll on its own.
    var holdsStill: Bool { reduceMotion && !askedFor }
    var host: NotchMascotHostView? { stage?.host }

    init(leads: Bool = true) {
        self.leads = leads
        super.init()
        NotchMascotYardPlay.enroll(self)
    }

    deinit {
        removeMonitors()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        peekTimer?.cancel()
    }


    /// A small figure walking at a few dozen points a second looks no
    /// smoother above 60 frames, and each frame moves a window. Up to 72, a
    /// 144 Hz display runs at half its rate rather than a third.
    static let frameRates = CAFrameRateRange(minimum: 30, maximum: 72, preferred: 60)
    /// Walking, at a few dozen points a second, a step every other frame of
    /// 60 looks the same and moves its window half as often, which is what
    /// the window server pays for. Flights, throws and the way home, fast
    /// and curved, keep the full rate.
    static let walkFrameRates = CAFrameRateRange(minimum: 24, maximum: 30, preferred: 30)
    var walkPaced = false
}

/// The desktop companion's window content: the companion, and the clicks and
/// drags on it, which the companion's own view never takes.
final class NotchMascotDesktopView: NSView {
    let host: NotchMascotHostView
    weak var controller: NotchMascotDesktop?

    /// What it holds and what floats off it, over it.
    let effects: NotchMascotPlayLayerView

    override init(frame frameRect: NSRect) {
        host = NotchMascotHostView(frame: CGRect(origin: .zero, size: frameRect.size))
        effects = NotchMascotPlayLayerView(frame: CGRect(origin: .zero, size: frameRect.size))
        super.init(frame: frameRect)
        host.autoresizingMask = [.width, .height]
        effects.autoresizingMask = [.width, .height]
        addSubview(host)
        addSubview(effects)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    // Something dropped on it: food it eats. Only names are read.
    func acceptDrops() {
        registerForDraggedTypes([.fileURL, .string, .URL])
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }
    override func mouseMoved(with event: NSEvent) {
        controller?.pointerMovedOver(NSEvent.mouseLocation)
    }
    private func drop(in info: NSDraggingInfo) -> NotchMascotSnackDrop? {
        let board = info.draggingPasteboard
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let links = board.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] ?? []
        let names = urls.map(\.lastPathComponent) + links.filter { !$0.isFileURL }.map(\.lastPathComponent)
        return NotchMascotSnackDrop.classify(text: board.string(forType: .string), fileNames: names)
    }
    private func overFigure(_ info: NSDraggingInfo) -> Bool {
        controller?.containsFigure(atWindowPoint: info.draggingLocation) == true
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        overFigure(sender) && drop(in: sender) != nil ? .copy : []
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        overFigure(sender) && drop(in: sender) != nil ? .copy : []
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard overFigure(sender), let drop = drop(in: sender) else { return false }
        controller?.dropped(drop)
        return true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Never intercept mouse clicks in the transparent padding around the companion.
        // Return super only when the click is on the companion figure itself.
        guard let controller, controller.containsFigure(atWindowPoint: point) else { return nil }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        controller?.pressBegan(at: NSEvent.mouseLocation, clicks: event.clickCount)
    }

    override func mouseDragged(with event: NSEvent) {
        controller?.pressMoved(to: NSEvent.mouseLocation)
    }

    override func mouseUp(with event: NSEvent) {
        controller?.pressEnded(at: NSEvent.mouseLocation)
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let menu = controller?.menu() else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }
}

final class NotchMascotDisplayLinkTarget: NSObject {
    weak var owner: NotchMascotDesktop?
    init(_ owner: NotchMascotDesktop) { self.owner = owner }
    @objc func step(_ link: CADisplayLink) { owner?.tick(link) }
}

enum NotchMascotPointerHub {
    private static let listeners = NSHashTable<NotchMascotDesktop>.weakObjects()
    static var monitors: [Any] = []

    static func add(_ desktop: NotchMascotDesktop) {
        listeners.add(desktop)
        guard monitors.isEmpty else { return }
        let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: moves, handler: { _ in
            let point = NSEvent.mouseLocation
            for item in listeners.allObjects { item.pointerMoved(point) }
        }) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: moves, handler: { event in
            let point = NSEvent.mouseLocation
            for item in listeners.allObjects { item.pointerMoved(point) }
            return event
        }) { monitors.append(local) }
        // A button held in another app may be a window on the move: it looks
        // at the windows more often until the button comes up.
        let presses: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: presses, handler: { event in
            let held = event.type == .leftMouseDown
            for item in listeners.allObjects { item.buttonChanged(held: held) }
        }) { monitors.append(global) }
    }

    static func remove(_ desktop: NotchMascotDesktop) {
        listeners.remove(desktop)
        guard listeners.allObjects.isEmpty else { return }
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
    }
}
