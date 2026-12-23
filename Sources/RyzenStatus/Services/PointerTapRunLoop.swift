// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreGraphics
import Foundation

/// The run loop that serves the event taps standing in the path of ordinary
/// clicks.
///
/// An active tap holds each event it asked for until its callback returns, so a
/// tap served by the main run loop makes every click in every app wait for
/// whatever this app happens to be drawing, reading or asking Accessibility at
/// that moment. Under a full-screen game that shows up as clicks arriving late
/// and, when the wait crosses the system's limit, as events the window server
/// drops on its way to disabling the tap.
///
/// This thread does nothing else: no UI and no timers, and Accessibility only
/// for a side button pressed in a browser, a moment at most. A tap served here
/// answers as soon as the event arrives, whatever the rest of the app is doing.
enum PointerTapRunLoop {
    /// Serves `source` on the pointer thread. The tap callback runs there, so
    /// everything it touches has to be safe away from the main thread.
    static func add(_ source: CFRunLoopSource) {
        thread.add(source)
    }

    /// Gives the source and its port back on the thread that owns them, once
    /// the callback that may be running there has returned.
    ///
    /// Never waits for that thread or a callback still in flight. The port is
    /// only invalidated after the tap has been switched off, so nothing arrives
    /// once the block has run, which is when `finished` is called.
    static func remove(_ source: CFRunLoopSource, invalidating port: CFMachPort?,
                       then finished: (() -> Void)? = nil) {
        thread.remove(source, invalidating: port, then: finished)
    }

    /// Built on first use: a feature that never runs never starts the thread.
    private static let thread = TapThread(name: "RyzenStatus Pointer Input")
}

/// The run loop that serves the taps every wheel event passes through.
///
/// It is not the pointer one because a tap there may have a question only the
/// main thread can answer, about a press on the Dock, and holds its whole thread until the answer comes. A wheel tap on that thread would
/// wait behind it, and scrolling would stop in every app for as long as this
/// one is busy. Nothing served here may wait for the main thread, for any
/// reason.
enum WheelTapRunLoop {
    /// As `PointerTapRunLoop.add`, on the wheel thread.
    static func add(_ source: CFRunLoopSource) {
        thread.add(source)
    }

    /// As `PointerTapRunLoop.remove`, on the wheel thread.
    static func remove(_ source: CFRunLoopSource, invalidating port: CFMachPort?) {
        thread.remove(source, invalidating: port)
    }

    /// Built on first use, like the pointer thread.
    private static let thread = TapThread(name: "RyzenStatus Wheel Input")
}

/// The run loop that serves the volume and brightness key taps.
///
/// A media key is always decided on the main thread, and its tap waits for the
/// answer for as long as it takes: giving up in between could split a key from
/// its release. On the pointer thread that wait would hold every click with it.
enum MediaKeyTapRunLoop {
    /// As `PointerTapRunLoop.add`, on the media key thread.
    static func add(_ source: CFRunLoopSource) {
        thread.add(source)
    }

    /// As `PointerTapRunLoop.remove`, on the media key thread.
    static func remove(_ source: CFRunLoopSource, invalidating port: CFMachPort?) {
        thread.remove(source, invalidating: port)
    }

    /// Built on first use, like the pointer thread.
    private static let thread = TapThread(name: "RyzenStatus Media Keys")
}

/// The run loop that serves the taps standing in the path of ordinary typing:
/// quit protection, cleaning mode, and the ones that are up only while a
/// shortcut is recorded, a window is being placed from the keyboard or a Dock
/// preview is open.
///
/// Served by the main run loop, each of them would make every key in every app
/// wait for whatever this app is doing. Here the keys that belong to nobody are
/// let go at once, and the few that do matter are put to the main thread
/// through `MainThreadGate`, which never waits for it without a limit.
///
/// It is not the pointer thread, so that a key waiting for its answer never
/// holds a click.
enum KeyTapRunLoop {
    /// As `PointerTapRunLoop.add`, on the key thread.
    static func add(_ source: CFRunLoopSource) {
        thread.add(source)
    }

    /// As `PointerTapRunLoop.remove`, on the key thread. `finished` runs there
    /// too, once no callback of this tap can start or be running any more.
    static func remove(_ source: CFRunLoopSource, invalidating port: CFMachPort?,
                       then finished: (() -> Void)? = nil) {
        thread.remove(source, invalidating: port, then: finished)
    }

    /// Built on first use, like the pointer thread.
    private static let thread = TapThread(name: "RyzenStatus Key Input")
}

/// A thread that runs its run loop for the taps handed to it and nothing else.
private final class TapThread {
    private let runLoop: CFRunLoop

    init(name: String) {
        var started: CFRunLoop?
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread {
            started = CFRunLoopGetCurrent()
            // A run loop with no source of its own returns immediately; this
            // port is never signalled and exists only to keep it alive.
            RunLoop.current.add(NSMachPort(), forMode: .common)
            ready.signal()
            while true {
                CFRunLoopRunInMode(.defaultMode, .greatestFiniteMagnitude, false)
            }
        }
        thread.name = name
        thread.qualityOfService = .userInteractive
        thread.start()
        // The wait orders the write above against the read below.
        ready.wait()
        runLoop = started!
    }

    func add(_ source: CFRunLoopSource) {
        CFRunLoopAddSource(runLoop, source, .commonModes)
    }

    func remove(_ source: CFRunLoopSource, invalidating port: CFMachPort?, then finished: (() -> Void)? = nil) {
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes)
            if let port {
                CFMachPortInvalidate(port)
            }
            finished?()
        }
        CFRunLoopWakeUp(runLoop)
    }
}
