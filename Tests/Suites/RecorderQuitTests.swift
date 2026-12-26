// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AVFoundation
import Foundation

/// Quitting right after Stop, by any way out of the app: the video is closed
/// and in its folder before the process goes.
enum RecorderQuitTests {
    static func run(_ suite: TestSuite) {
        replies(suite)
        repliesInsideAQuit(suite)
        waitsOfANewCopy(suite)
        relaunch(suite)
        everyWayOut(suite)
        RecorderFixtures.wait(suite, "saving while the app leaves") { try await saves(suite) }
    }

    private static func turn(_ mode: RunLoop.Mode = .default, for seconds: TimeInterval, until done: () -> Bool) {
        let end = Date(timeIntervalSinceNow: seconds)
        while !done(), Date() < end { RunLoop.main.run(mode: mode, before: Date(timeIntervalSinceNow: 0.01)) }
    }

    private static func replies(_ suite: TestSuite) {
        var count = 0
        let work = DispatchGroup()
        RecorderSupport.whenDone(work, limit: nil) { count += 1 }
        suite.expect(count == 1, "with nothing to close, the quit goes on at once")

        count = 0
        work.enter()
        RecorderSupport.whenDone(work, limit: 0.4) { count += 1 }
        turn(for: 0.1) { false }
        suite.expect(count == 0, "the quit waits while the video is being closed")
        work.leave()
        turn(for: 2) { count > 0 }
        turn(for: 0.6) { false }
        suite.expect(count == 1, "it goes on once, also after the limit has passed (\(count))")

        count = 0
        work.enter()
        RecorderSupport.whenDone(work, limit: 0.1) { count += 1 }
        turn(for: 2) { count > 0 }
        suite.expect(count == 1, "a video that never closes does not keep the app for ever")
        work.leave()
        turn(for: 0.2) { false }
        suite.expect(count == 1, "and its late end does not answer the quit again (\(count))")
        suite.expect(ScreenRecorderService.videoQuitWait < SingleInstance.takeoverWait,
                     "a new copy that waits for this one waits longer than this one does")
    }

    /// The updater quits from a main-queue callback. The answer is waited for in
    /// a modal loop inside it, where the main queue delivers nothing.
    private static func repliesInsideAQuit(_ suite: TestSuite) {
        var value: Int?
        var replied = false
        var queueDelivered = false
        var finished = false
        DispatchQueue.main.async {
            let work = DispatchGroup()
            work.enter()
            DispatchQueue.main.async { queueDelivered = true }
            Task.detached {
                // What closing a video asks of the main thread: its samplers.
                let answer = await RecorderWriter.valueOnMainRunLoop { 7 }
                RecorderWriter.onMainRunLoop(modes: RecorderWriter.videoModes) {
                    value = answer
                    work.leave()
                }
            }
            RecorderSupport.whenDone(work, limit: 5) { replied = true }
            turn(.modalPanel, for: 5) { replied }
            suite.expect(!queueDelivered, "the main queue is held for as long as the quit waits")
            finished = true
        }
        turn(for: 10) { finished }
        suite.expect(value == 7 && replied, "a video is still closed and the quit answered")

        // Outside of a quit the main thread may be busy with an open menu.
        var delivered = false
        RecorderWriter.onMainRunLoop(modes: RecorderWriter.videoModes) { delivered = true }
        turn(for: 1) { delivered }
        suite.expect(delivered && RecorderWriter.videoModes.contains(.common),
                     "a video that ends while a menu is open does not wait for the menu")
    }

    private static func waitsOfANewCopy(_ suite: TestSuite) {
        typealias Look = (SingleInstance.Attempt, SingleInstance.Holder?)
        func decide(_ looks: [Look], replaces: Bool = false) -> (decision: SingleInstance.Decision, waited: TimeInterval) {
            var index = 0
            var waited: TimeInterval = 0
            let decision = SingleInstance.decide(
                claim: { looks[min(index, looks.count - 1)].0 }, holder: { looks[min(index, looks.count - 1)].1 },
                replaces: { _, _ in replaces }, askToQuit: { _ in true }, pause: { waited += $0; index += 1 })
            return (decision, waited)
        }
        func looks(_ holder: SingleInstance.Holder, seconds: TimeInterval) -> [Look] {
            Array(repeating: (.taken, holder), count: Int(seconds * 10))
        }
        suite.expect(SingleInstance.Holder(text: SingleInstance.Holder.saving.text) == .saving
                     && SingleInstance.Holder(text: "saving 12") == nil, "a copy says that it is saving")
        let saved = decide(looks(.saving, seconds: 40) + looks(.quitting, seconds: 10) + [(.claimed, .quitting)])
        suite.expect(saved.decision == .start && saved.waited > 49,
                     "a new copy waits for a recording to be closed and then for the exit (\(saved.waited) s)")
        let asked = decide([(.taken, .running(7, build: "1/1/A"))] + looks(.saving, seconds: 40)
                           + looks(.quitting, seconds: 30) + [(.claimed, .quitting)], replaces: true)
        suite.expect(asked.decision == .start && asked.waited > 69, "and so does one that takes its place")
        let stuck = decide([(.taken, .saving)])
        suite.expect(stuck.decision == .start && abs(stuck.waited - SingleInstance.takeoverWait) < 0.2,
                     "a copy stuck while saving does not keep the app from starting (\(stuck.waited) s)")
    }

    /// `open` before the old copy is gone only reaches that copy.
    private static func relaunch(_ suite: TestSuite) {
        let old = Process()
        old.executableURL = URL(fileURLWithPath: "/bin/sleep")
        old.arguments = ["1.2"]
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.standardError = FileHandle.nullDevice
        do {
            try old.run()
            // Nothing is there to open.
            helper.arguments = ["-c", FeatureRuntime.relaunchCommand, "relaunch-test",
                                "/nowhere/\(UUID().uuidString).app", String(old.processIdentifier)]
            try helper.run()
        } catch {
            suite.expect(false, "the restart helper starts: \(error)")
            return
        }
        Thread.sleep(forTimeInterval: 0.6)
        suite.expect(old.isRunning && helper.isRunning, "a restart waits while the old copy is closing a recording")
        old.waitUntilExit()
        turn(for: 5) { !helper.isRunning }
        suite.expect(!helper.isRunning && helper.terminationStatus != 0, "and opens the app once it is gone")
        if helper.isRunning { helper.terminate() }
    }

    /// The pieces above only help if every exit goes through them.
    private static func everyWayOut(_ suite: TestSuite) {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/RyzenStatus")
        func source(_ path: String) -> String {
            (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
        }
        let delegate = source("App/AppDelegate.swift")
        let quit = delegate.range(of: "func applicationShouldTerminate(").map { delegate[$0.lowerBound...].prefix(3800) } ?? ""
        suite.expect(quit.contains("ScreenRecorderService.shared.beginTermination()")
                     && quit.contains("ScreenRecorderService.shared.finishBeforeTermination(replyAfterMoves)")
                     && quit.contains("whenDone(FinderCutPaste.underWay.group")
                     && quit.contains("return .terminateLater"), "a quit waits for the recorder and for files on their way")
        let service = source("Services/Recorder/ScreenRecorderService.swift")
        suite.expect(!service.isEmpty && !service.contains("MainActor.run"),
                     "closing a recording never asks the main queue, which a quit can hold")
        let uninstall = source("Services/SelfUninstall.swift")
        suite.expect(uninstall.contains("beginTermination(uninstalling: true)"), "and says that nothing private stays")
        let wait = uninstall.range(of: "afterRecordings {")?.lowerBound
        let removal = uninstall.range(of: "                    removePreferences()")?.lowerBound
        suite.expect(wait != nil && removal != nil && wait! < removal!,
                     "the uninstaller saves the recording before it removes the folder it lives in")
    }

    private static func saves(_ suite: TestSuite) async throws {
        try await RecorderFixtures.withFolder("recorder-quit-test") { folder in
            func take() async throws -> RecorderTakeStore.Take {
                try await RecorderFixtures.record(rate: 60, slots: Array(0..<30), seconds: 0.5,
                                                  in: folder.appendingPathComponent(UUID().uuidString))
            }
            let store = RecorderTakeStore(root: folder.appendingPathComponent("Recordings"))
            let desktop = folder.appendingPathComponent("recording.mov")
            let first = try await take()
            suite.expect(store.saveWhileQuitting(first, to: [desktop]) == desktop, "the video is put in its folder")
            let levels = try await RecorderFixtures.shownLevels(desktop)
            suite.expect(levels.count >= 30, "and it opens (\(levels.count) frames)")
            suite.expect(!FileManager.default.fileExists(atPath: first.folder.path), "nothing is left behind")

            let gone = folder.appendingPathComponent("not-there/recording.mov")
            let other = folder.appendingPathComponent("other.mov")
            let second = try await take()
            suite.expect(store.saveWhileQuitting(second, to: [gone, other]) == other,
                         "a folder that refuses the video hands it to the next one")
            let third = try await take()
            suite.expect(store.saveWhileQuitting(third, to: [gone]) == nil
                         && FileManager.default.fileExists(atPath: third.videoURL.path),
                         "with nowhere to put it, the private copy stays")

            // Whose private copy is found again, and whose is not.
            func settled(audio: Bool, written: Bool, uninstalling: Bool) throws -> (saved: Bool, kept: Bool) {
                guard let take = store.makeTake(audioContainer: audio ? .m4a : nil) else { throw RecorderFixtures.Failure.write }
                try Data([1, 2, 3]).write(to: take.videoURL)
                let place = folder.appendingPathComponent("\(UUID().uuidString).\(take.videoURL.pathExtension)")
                store.settleWhileQuitting(take, written: written, uninstalling: uninstalling, destinations: [gone, place])
                return (FileManager.default.fileExists(atPath: place.path),
                        FileManager.default.fileExists(atPath: take.videoURL.path))
            }
            for uninstalling in [false, true] {
                suite.expect(try settled(audio: false, written: true, uninstalling: uninstalling) == (true, false),
                             "a video goes to its folder (\(uninstalling))")
                suite.expect(try settled(audio: false, written: false, uninstalling: uninstalling) == (false, false),
                             "one that could not be closed is not kept (\(uninstalling))")
                suite.expect(try settled(audio: true, written: false, uninstalling: uninstalling) == (false, true),
                             "sound that could not be closed stays for the next launch to try (\(uninstalling))")
            }
            suite.expect(try settled(audio: true, written: true, uninstalling: false) == (false, true),
                         "finished sound waits for the next launch")
            suite.expect(try settled(audio: true, written: true, uninstalling: true) == (true, false),
                         "and leaves the private folder when that folder is about to go")

            let places = ScreenRecorderService.quitDestinations(strings: .enUS, fileExtension: "mov")
                .map { $0.deletingLastPathComponent().lastPathComponent }
            suite.expect(places.count == 3 && places.last == "Movies" && places[1] == "Desktop",
                         "a person who keeps the app out of the Desktop finds the video in Movies (\(places))")
        }
    }
}
