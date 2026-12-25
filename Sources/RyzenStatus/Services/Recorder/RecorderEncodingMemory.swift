// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import AVFoundation
import IOKit

/// The settings that the encoders of this Mac have already taken, so that the
/// next video of the same kind starts without asking them again: every question
/// opens the encoder, which on a Radeon turns the whole video engine on and off.
///
/// Only what worked is kept. A refusal is asked again the next time, and all of
/// it is forgotten when the Mac wakes up, when a display or a graphics card
/// comes, goes or changes, and when the video engine says anything new of
/// itself.
final class RecorderEncodingMemory: @unchecked Sendable {
    static let shared = RecorderEncodingMemory()

    /// A video, with everything that can change the answer: the file it goes
    /// in, the codec that was asked for, and its settings in both codecs, which
    /// hold the size, the rate, the bit rate and the key frames.
    struct Question: Equatable {
        let container: AVFileType
        let codec: AVVideoCodecType?
        let radeonHEVC: Bool
        let hevc: [String: Any]
        let h264: [String: Any]

        static func == (a: Question, b: Question) -> Bool {
            a.container == b.container && a.codec == b.codec && a.radeonHEVC == b.radeonHEVC
                && (a.hevc as NSDictionary).isEqual(to: b.hevc) && (a.h264 as NSDictionary).isEqual(to: b.h264)
        }
    }

    /// The state of the Mac an answer is good for.
    struct Moment: Equatable {
        fileprivate let engine: NSDictionary
        fileprivate let lastWake: Int64
        fileprivate let graphics: [UInt64]
        fileprivate let displayChanges: Int
    }

    /// More kinds of video than anyone goes back and forth between.
    static let limit = 32

    private let lock = NSLock()
    private let lastWake: () -> Int64
    private let graphics: () -> [UInt64]
    private let center: NotificationCenter
    private var observer: (any NSObjectProtocol)?
    private var displayChanges = 0
    private var moment: Moment?
    private var answers: [(question: Question, settings: [String: Any])] = []

    init(center: NotificationCenter = .default,
         lastWake: @escaping () -> Int64 = RecorderEncodingMemory.systemLastWake,
         graphics: @escaping () -> [UInt64] = RecorderEncodingMemory.graphicsCards) {
        self.center = center
        self.lastWake = lastWake
        self.graphics = graphics
        observer = center.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                      object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            lock.withLock { self.displayChanges += 1 }
        }
    }

    deinit { observer.map(center.removeObserver) }

    func moment(_ engine: RadeonVideoEngine) -> Moment {
        let wake = lastWake(), cards = graphics()
        return lock.withLock {
            Moment(engine: engine.standing, lastWake: wake, graphics: cards, displayChanges: self.displayChanges)
        }
    }

    func answer(to question: Question, at moment: Moment) -> [String: Any]? {
        lock.withLock {
            guard self.moment == moment else {
                answers = []
                return nil
            }
            return answers.first { $0.question == question }?.settings
        }
    }

    /// `asked` is the state when the encoders were asked and `now` the one after
    /// they answered. An answer with a change in between is not kept.
    func keep(_ settings: [String: Any], for question: Question, asked: Moment, now: Moment) {
        guard asked == now else { return }
        lock.withLock {
            if moment != now { answers = [] }
            moment = now
            answers.removeAll { $0.question == question }
            answers.append((question, settings))
            if answers.count > Self.limit { answers.removeFirst() }
        }
    }

    /// When the Mac last woke up, in microseconds, and 0 before the first
    /// sleep. Read and not listened for: a recording can start before the
    /// notification of the wake is delivered.
    static func systemLastWake() -> Int64 {
        var time = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.waketime", &time, &size, nil, 0) == 0 else { return 0 }
        return Int64(time.tv_sec) * 1_000_000 + Int64(time.tv_usec)
    }

    /// The graphics cards with a driver, by the number the registry gives each
    /// one when it appears. A card that leaves and comes back has another.
    static func graphicsCards() -> [UInt64] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS
        else { return [] }
        defer { IOObjectRelease(iterator) }
        var cards: [UInt64] = []
        while case let card = IOIteratorNext(iterator), card != 0 {
            defer { IOObjectRelease(card) }
            var id: UInt64 = 0
            if IORegistryEntryGetRegistryEntryID(card, &id) == KERN_SUCCESS { cards.append(id) }
        }
        return cards.sorted()
    }
}
