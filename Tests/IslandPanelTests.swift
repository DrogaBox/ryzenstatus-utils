// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import SwiftUI
import Foundation

/// The island, the popover and the menu bar after their review: the opening
/// motion, the clock, the AppleScript queue, the now-playing reading and its
/// clock, the hardware alerts, the panel's core grid, the process inspector,
/// the capsule's middle, Reduce Motion and the localized strings.
enum IslandPanelTests {
    static func run(_ suite: TestSuite) {
        openingMotionSettles(suite)
        averageClockNeverNaN(suite)
        oneAppleScriptQueue(suite)
        lyricsAnswersOnTheirQueue(suite)
        animatedArtworkOnDemand(suite)
        processInspector(suite)
        hardwareAlerts(suite)
        coreGridDrivesTheModel(suite)
        leaveReminderComesBack(suite)
        readingOnItsOwnClock(suite)
        focusReaderLetsGo(suite)
        menuBarWaitsForSomeone(suite)
        automationOffTheMainThread(suite)
        capsuleCenterWhereItShows(suite)
        artworkDownloads(suite)
        marqueeRestsQuietly(suite)
        marqueeMovesItsLayer(suite)
        hiddenHoverSkipsFarMoves(suite)
        companionLoopsPace(suite)
        accessibilityAndReduceMotion(suite)
        localizedStrings(suite)
        permissionRepair(suite)
    }

    // MARK: Phase 1

    private static func openingMotionSettles(_ suite: TestSuite) {
        let from = CGSize(width: 200, height: 32)
        let to = CGSize(width: 640, height: 320)
        // With Reduce Motion on the squash is skipped too, so the rule holds
        // either way; it only proves the change with Reduce Motion off.
        suite.expect(abs(NotchMotion.size(at: 1.5, from: from, to: to).height - 320) <= NotchMotion.settledDistance,
                     "the opening island has reached its height after 1.5 s")
        suite.expect(NotchMotion.settlingTime(from: from, to: to) < 1.0, "the opening settles within a second")
        let frames = NotchMotion.frames(from: from, to: to)
        suite.expect(frames.sizes.count >= 2 && abs(frames.sizes[frames.sizes.count - 2].height - 320) <= 1,
                     "the frame before the last is already at the target, so the last one does not jump")
        let source = text("Sources/RyzenStatus/Services/Notch/NotchSupport.swift", suite)
        suite.expect(!source.contains("impactNorm"), "no landing term lingers in the opening motion")
    }

    private static func averageClockNeverNaN(_ suite: TestSuite) {
        suite.expect(SystemSection.averageFrequencyGHz([]) == 0, "no cores, no clock")
        let logical = CoreSnapshot(id: 0, freqMHz: 4000, loadPct: 10, isLogical: true)
        suite.expect(SystemSection.averageFrequencyGHz([logical]) == 0, "logical threads alone give zero, not NaN")
        let cores = [CoreSnapshot(id: 0, freqMHz: 4000, loadPct: 10, isLogical: false),
                     CoreSnapshot(id: 1, freqMHz: 3000, loadPct: 10, isLogical: false), logical]
        suite.expectClose(SystemSection.averageFrequencyGHz(cores), 3.5, "the mean of the physical cores")
    }

    private static func oneAppleScriptQueue(_ suite: TestSuite) {
        for path in ["Sources/RyzenStatus/Services/NowPlaying/NowPlayingAutomation.swift",
                     "Sources/RyzenStatus/Services/NowPlaying/NowPlayingSupport.swift",
                     "Sources/RyzenStatus/Services/NowPlaying/NowPlayingLyricsCenter.swift"] {
            let source = text(path, suite)
            suite.expect(!source.contains("executeAndReturnError("), "\(path) runs its scripts on the shared queue")
        }
        let shell = text("Sources/RyzenStatus/Services/ShellSupport.swift", suite)
        suite.expect(shell.contains("static func execute(_ script: NSAppleScript, error: inout NSDictionary?)")
                     && shell.contains("DispatchQueue(label: \"com.ryzenstatus.utils.applescript\""),
                     "one serial queue runs every AppleScript")
    }

    private static func lyricsAnswersOnTheirQueue(_ suite: TestSuite) {
        let source = text("Sources/RyzenStatus/Services/NowPlaying/NowPlayingLyricsCenter.swift", suite)
        let music = section(of: source, from: "private func fetchMusicAppLyrics", to: "private func getJSON")
        let json = section(of: source, from: "private func getJSON", to: "private func deliver")
        suite.expect(!music.isEmpty && music.contains("deliver(") && !music.contains("completion("),
                     "Music's lyrics answer through the queue")
        suite.expect(!json.isEmpty && json.contains("deliver(") && !json.contains("completion("),
                     "web lyrics answer through the queue")
    }

    private static func animatedArtworkOnDemand(_ suite: TestSuite) {
        let artwork = text("Sources/RyzenStatus/Services/NowPlaying/NowPlayingAnimatedArtwork.swift", suite)
        suite.expect(artwork.contains("guard displayDemand > 0 else { return }"),
                     "nothing is looked up while no surface shows the stream")
        suite.expect(artwork.contains("&& !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion"),
                     "nothing is looked up under Reduce Motion")
        suite.expect(!section(of: artwork, from: "func clearCache()", to: "func beginDisplay()").contains("queue.async"),
                     "the cache is cleared on the thread that writes it")
        suite.expect(section(of: artwork, from: "func endDisplay()", to: "\n    }").contains("streamURL = nil"),
                     "the last surface leaving drops the stream, so the next never starts on the old video")
        suite.expect(artwork.contains("didChangeOcclusionStateNotification"), "the video pauses while its window is hidden")
        let controller = text("Sources/RyzenStatus/Services/NowPlaying/NowPlayingPopupController.swift", suite)
        suite.expect(controller.contains("panel.contentViewController = nil"),
                     "the detached window lets its content go when it closes")
        let popup = text("Sources/RyzenStatus/UI/NowPlaying/NowPlayingPopupView.swift", suite)
        suite.expect(popup.contains("!reduceMotion ? animatedArtworkCenter.streamURL"), "the popup keeps a still cover under Reduce Motion")
    }

    private static func processInspector(_ suite: TestSuite) {
        let pid = getpid()
        suite.expect(ProcessDetailSheet.executablePath(of: pid) != nil, "the running test's path is read")
        suite.expect(ProcessDetailSheet.executablePath(of: -1) == nil, "a missing process has no invented path")
        let first = KillProcessService.startTime(for: pid)
        suite.expect(first != nil && first == KillProcessService.startTime(for: pid),
                     "a process keeps its start time, the identity a kill is checked against")
        let sheet = text("Sources/RyzenStatus/UI/MenuPanel/ProcessDetailSheet.swift", suite)
        suite.expect(sheet.contains("KillProcessService.shared.kill(pid:") && !sheet.contains("kill(row.pid, SIGKILL)"),
                     "Force Quit goes through the shared safe kill")
        suite.expect(sheet.contains("KillProcessService.startTime(for: pid) == startedAt"),
                     "a process still there with the same start time reports a failed kill")
        suite.expect(!sheet.contains("/System/Library/CoreServices/") && !sheet.contains("Native Architecture")
                     && !sheet.contains("row.value <= 2000") && !sheet.contains("Timer.publish"),
                     "no invented path, no architecture claim, no GPU share as CPU, no per-render timer")
        suite.expect(sheet.contains("occlusionState.contains(.visible)") && sheet.contains(".task(id: visibility.isVisible)"),
                     "the inspector samples only while its window can be seen")
        for literal in ["\"Done\"", "\"Cancel\"", "\"Copy Path\"", "\"CPU LOAD\"", "Process Inspector —"] {
            suite.expect(!sheet.contains(literal), "the inspector shows no English literal \(literal)")
        }
    }

    private static func hardwareAlerts(_ suite: TestSuite) {
        let rules = NotchHardwareAlertSupport.self
        suite.expect(rules.nextStreak(2, value: 86, trigger: 85, release: 78) == 3, "a hot reading extends the streak")
        suite.expect(rules.nextStreak(2, value: 80, trigger: 85, release: 78) == 2, "between the marks the streak holds")
        suite.expect(rules.nextStreak(2, value: 70, trigger: 85, release: 78) == 0, "a cool reading resets it")
        // The island's marks follow Monitor > Alerts (the bug: a fixed 85 °C fired with the limit at 90).
        let marksDefaults = ScratchDefaults.make("island-hardware-alerts")
        marksDefaults.set(90, forKey: DefaultsKey.monitorAlertCPUTemperatureThreshold)
        marksDefaults.set(150, forKey: DefaultsKey.monitorAlertCPUPowerThreshold)
        let thermal = rules.thermalMarks(marksDefaults)
        suite.expect(thermal.trigger == 90 && thermal.release == 83, "the island's hot-CPU mark is the Monitor temperature limit")
        suite.expect(rules.nextStreak(2, value: 85, trigger: thermal.trigger, release: thermal.release) == 2,
                     "85 °C does not count toward a 90 °C limit")
        let power = rules.powerMarks(marksDefaults)
        suite.expect(power.trigger == 150 && power.release == 140, "the island's high-power mark is the Monitor CPU power limit")
        marksDefaults.set(0, forKey: DefaultsKey.monitorAlertCPUTemperatureThreshold)
        suite.expect(rules.thermalMarks(marksDefaults).trigger == 90, "an unset temperature limit falls back to 90 °C")
        let now = Date(timeIntervalSinceReferenceDate: 1000)
        suite.expect(rules.cooledDown(nil, now: now, cooldown: 35), "the first alert is always allowed")
        suite.expect(!rules.cooledDown(now.addingTimeInterval(-10), now: now, cooldown: 35), "a recent alert holds the next")
        suite.expect(rules.cooledDown(now.addingTimeInterval(-35), now: now, cooldown: 35), "the cooldown ends")
        powerAlerts(suite)
        heatAlerts(suite)
        // Feeds `readings` (rpm, driven) one second apart and says whether the fan stalls at the end.
        func stallsAfter(_ readings: [(UInt64, Bool)]) -> Bool {
            var track = rules.FanTrack()
            var at = now
            for (rpm, driven) in readings {
                at = at.addingTimeInterval(1)
                track = rules.track(track, rpm: rpm, driven: driven, now: at)
            }
            return rules.stalls(track, now: at)
        }
        let steady = Array(repeating: (UInt64(900), true), count: 12)
        let stopped = Array(repeating: (UInt64(0), true), count: 7)
        suite.expect(stallsAfter(steady + stopped), "a fan that turned steadily and reads zero for a while has stalled")
        suite.expect(!stallsAfter(steady + Array(stopped.prefix(2))), "a short run of zeros is a glitch, not a stall")
        suite.expect(!stallsAfter(steady + Array(repeating: (UInt64(0), false), count: 7)),
                     "a fan stopped on purpose (zero duty) never stalls")
        suite.expect(!stallsAfter([(0, true), (0, true), (1300, true), (1300, true)] + stopped),
                     "an empty header with a stray reading never stalls")
        suite.expect(!stallsAfter(steady + [(0, true), (0, true), (0, true), (850, true)] + Array(stopped.prefix(3))),
                     "a fan that turns again starts its count over")

        let service = text("Sources/RyzenStatus/Services/Notch/NotchHardwareAlertService.swift", suite)
        suite.expect(!service.contains("@unchecked Sendable") && !service.contains("Fan Check")
                     && !service.contains("snapshot.gpuFan"),
                     "no unchecked sendability, no English title, no rule on the GPU fan that never reads zero")
        if let show = service.range(of: "NotchService.shared.show("),
           let play = service.range(of: "NotchSoundCueService.shared.play(") {
            suite.expect(show.lowerBound < play.lowerBound, "an alert plays its sound only once the island took it")
        } else {
            suite.expect(false, "the alert service shows notices and plays sounds")
        }
        let notch = text("Sources/RyzenStatus/Services/Notch/NotchService.swift", suite)
        suite.expect(section(of: notch, from: "private func tearDownPresentation()", to: "\n    }\n")
            .contains("NotchHardwareAlertService.shared.stop()"),
                     "alerts stop with the island's presentation, as on the lock screen")
    }

    /// Which notices `readings` (socket watts, the limit read with them) bring,
    /// one second apart and all taken by the island, with the mark at 120 W. The
    /// table's own PPT value is `offset` from the socket's, or missing.
    private static func powerNotices(_ readings: [(Double, Double?)], mark: Double = 120, offset: Double? = nil)
        -> [NotchHardwareAlertSupport.PowerLevel] {
        let rules = NotchHardwareAlertSupport.self
        var track = rules.PowerTrack()
        var limit: Double?
        var at = Date(timeIntervalSinceReferenceDate: 1000)
        var said: [NotchHardwareAlertSupport.PowerLevel] = []
        for (watts, read) in readings {
            at = at.addingTimeInterval(1)
            let reading = rules.limitReading(value: offset.map { watts + $0 }, limit: read, socket: watts, lastLimit: limit)
            limit = reading?.limit
            track = rules.track(track, power: watts, marks: (mark, mark - 10), reading: reading, now: at)
            if let level = track.due {
                said.append(level)
                track.spoke(level)
            }
        }
        return said
    }

    private static func powerAlerts(_ suite: TestSuite) {
        let rules = NotchHardwareAlertSupport.self
        func hold(_ watts: Double, of limit: Double?, _ count: Int) -> [(Double, Double?)] {
            Array(repeating: (watts, limit), count: count)
        }
        let quiet = Int(rules.quietAfter)
        suite.expect(powerNotices(hold(125, of: 142, 600)) == [.high], "125 W of 142 W is high power, once, never the limit")
        suite.expect(powerNotices(hold(140, of: 142, 600)) == [.atLimit], "140 W of 142 W is at the limit, once")
        suite.expect(powerNotices(hold(140, of: 142, 2) + hold(100, of: 142, 5)).isEmpty, "two readings are not enough")
        suite.expect(powerNotices([(140, 142), (140, 142), (130, 142), (140, 142), (140, 142)]) == [.high],
                     "readings at the limit count only in a row")
        suite.expect(powerNotices(hold(140, of: nil, 600)) == [.high], "with the limit unknown it is only high power")
        suite.expect(powerNotices(hold(110, of: nil, 600)).isEmpty, "below the mark with the limit unknown says nothing")
        suite.expect(powerNotices(hold(88, of: 88, 600)).isEmpty, "at a limit under the mark it says nothing")
        suite.expect(powerNotices(hold(142, of: 142, 600), mark: 150).isEmpty, "a mark above the limit keeps it quiet")
        suite.expect(powerNotices(hold(88, of: 88, 600), mark: 80) == [.atLimit], "a mark below the limit speaks at the limit")
        suite.expect(powerNotices(hold(134, of: 142, 600), offset: 6) == [.atLimit],
                     "the table's PPT value says it is at the limit, not the socket power")
        suite.expect(powerNotices(hold(140, of: 142, 600), offset: -6) == [.high],
                     "a socket power near the limit is not the limit while the PPT value is below it")
        suite.expect(powerNotices(hold(117, of: 120, 600), offset: 3).isEmpty, "the mark is on the socket power")
        suite.expect(powerNotices(hold(125, of: 142, 60) + hold(141, of: 142, 60) + hold(125, of: 142, 60)
                                  + hold(141, of: 142, 60)) == [.high, .atLimit],
                     "reaching the limit speaks once more, and going back does not")
        suite.expect(powerNotices([(125, 142), (125, 142)] + hold(141, of: 142, 60)) == [.atLimit],
                     "a quick rise to the limit speaks once")
        suite.expect(powerNotices(hold(125, of: 200, 60) + hold(125, of: 128, 60)) == [.high, .atLimit],
                     "a limit lowered while running counts at once")
        suite.expect(powerNotices(hold(141, of: 142, 2) + hold(141, of: 200, 60)) == [.high],
                     "a limit raised while running is no longer reached")
        suite.expect(powerNotices([(50, 142)] + hold(140, of: nil, 60)) == [.atLimit], "the last limit read is kept")
        suite.expect(powerNotices((0..<900).map { ($0 % 20 < 10 ? 123 : 105, 142) }) == [.high],
                     "power hovering around the mark speaks once")
        suite.expect(powerNotices(hold(125, of: 142, 60) + hold(60, of: 142, quiet - 10) + hold(125, of: 142, 60)) == [.high],
                     "a pause in a long build is the same stretch")
        suite.expect(powerNotices(hold(125, of: 142, 60) + hold(60, of: 142, quiet + 1) + hold(125, of: 142, 60))
                     == [.high, .high], "after a long calm a new stretch speaks again")
        suite.expect(rules.limitReading(value: 90, limit: 0, socket: 100, lastLimit: nil) == nil
                     && rules.limitReading(value: 90, limit: .nan, socket: 100, lastLimit: 142) == .init(watts: 100, limit: 142),
                     "a limit of zero or no number is not a limit")
        suite.expect(rules.limitReading(value: 141, limit: 142, socket: 135, lastLimit: 88) == .init(watts: 141, limit: 142)
                     && rules.limitReading(value: 0, limit: 142, socket: 135, lastLimit: nil) == .init(watts: 135, limit: 142),
                     "value and limit come from one reading, and the socket power fills in for a missing value")
        let english = FeatureStrings.notchIslandExtras(.enUS)
        suite.expect(english.powerDetail(.atLimit, watts: 134, reading: .init(watts: 139.6, limit: 142)) == "140 of 142 W"
                     && english.powerDetail(.high, watts: 125.2, reading: .init(watts: 130, limit: 142)) == "125 W",
                     "the limit notice shows both numbers, the other one the power")
    }

    private static func heatAlerts(_ suite: TestSuite) {
        let rules = NotchHardwareAlertSupport.self
        func notices(_ readings: [Double]) -> [Double] {
            var track = rules.HeatTrack()
            var at = Date(timeIntervalSinceReferenceDate: 1000)
            var said: [Double] = []
            for temperature in readings {
                at = at.addingTimeInterval(1)
                track = rules.track(track, temperature: temperature, marks: (90, 83), now: at)
                if track.due {
                    said.append(temperature)
                    track.spoke(temperature)
                }
            }
            return said
        }
        func hold(_ temperature: Double, _ count: Int) -> [Double] { Array(repeating: temperature, count: count) }
        let quiet = Int(rules.quietAfter)
        suite.expect(notices(hold(91, 600)) == [91], "a hot CPU speaks once")
        suite.expect(notices(hold(91, 60) + hold(96, 60)) == [91, 96], "a hotter CPU speaks again")
        suite.expect(notices(hold(91, 60) + [97, 97, 91, 97, 97] + hold(91, 60)) == [91], "a short spike does not")
        suite.expect(notices(hold(91, 60) + hold(70, quiet - 10) + hold(91, 60)) == [91], "a short pause is the same stretch")
        suite.expect(notices(hold(91, 60) + hold(70, quiet + 1) + hold(91, 60)) == [91, 91], "after a long calm it speaks again")
    }

    private static func coreGridDrivesTheModel(_ suite: TestSuite) {
        var demand = AmdLiveSyncDemand()
        suite.expect(demand.begin(), "the first view starts the loop")
        suite.expect(!demand.begin(), "a second view joins it")
        suite.expect(!demand.end(), "one view leaving keeps it")
        suite.expect(demand.end(), "the last view leaving stops it")
        suite.expect(!demand.end() && demand.clients == 0, "an extra leave never goes below zero")
        suite.expect(CPUCoreGridView.wantsLiveSMU(metric: .clock, onScreen: true), "an SMU mode on screen keeps the model live")
        suite.expect(!CPUCoreGridView.wantsLiveSMU(metric: .load, onScreen: true), "the load view runs no SMU loop")
        suite.expect(!CPUCoreGridView.wantsLiveSMU(metric: .temp, onScreen: false), "nothing off screen")

        let section = text("Sources/RyzenStatus/UI/MenuPanel/AmdControlSection.swift", suite)
        suite.expect(!section.contains("Timer.scheduledTimer") && !section.contains("loadTimer")
                     && section.contains("controls.beginLiveSync()") && section.contains("controls.endLiveSync()"),
                     "the AMD section shares the model's one loop")
        let monitor = text("Sources/RyzenStatus/UI/Dashboard/MonitorWindowController.swift", suite)
        suite.expect(!monitor.contains("amdSyncTimer") && !monitor.contains("Timer.scheduledTimer")
                     && monitor.contains("AmdPowerControlsModel.shared.beginLiveSync()")
                     && monitor.contains("AmdPowerControlsModel.shared.endLiveSync()"),
                     "the Monitor window shares it too, only for its Processor section")
        let grid = text("Sources/RyzenStatus/UI/MenuPanel/CPUCoreGridView.swift", suite)
        suite.expect(grid.contains("beginLiveSync()") && grid.contains("endLiveSync()"),
                     "the grid keeps the model live itself")
        let system = text("Sources/RyzenStatus/UI/MenuPanel/SystemSection.swift", suite)
        suite.expect(!system.contains("stays a passive consumer"), "the System section no longer waits on the AMD tab")
    }

    private static func leaveReminderComesBack(_ suite: TestSuite) {
        let source = text("Sources/RyzenStatus/Services/Notch/NotchLeaveService.swift", suite)
        suite.expect(source.contains("if announce(event:") && source.contains("addingTimeInterval(60)"),
                     "a refused leave reminder tries again each minute")
    }

    // MARK: Phase 2

    private static func readingOnItsOwnClock(_ suite: TestSuite) {
        let at = { (seconds: Double) in Date(timeIntervalSinceReferenceDate: seconds) }
        var old = NowPlayingSnapshot()
        old.title = "Song"
        old.isPlaying = true
        old.elapsed = 30
        old.duration = 200
        old.sampledAt = at(100)
        suite.expectClose(old.position(at: at(105)) ?? -1, 35, "the playhead moves on while playing")
        var paused = old
        paused.isPlaying = false
        suite.expectClose(paused.position(at: at(105)) ?? -1, 30, "the playhead stays while paused")
        suite.expectClose(old.position(at: at(1000)) ?? -1, 200, "never past the end")

        var later = old
        later.elapsed = 32
        later.sampledAt = at(102)
        suite.expect(NowPlayingSnapshot.continues(old, with: later), "two seconds on, a playing song says nothing new")
        var seek = later
        seek.elapsed = 44
        suite.expect(!NowPlayingSnapshot.continues(old, with: seek), "a jump past a second is a seek and publishes")
        var stopped = later
        stopped.isPlaying = false
        suite.expect(!NowPlayingSnapshot.continues(old, with: stopped), "pausing publishes")
        var stillPaused = paused
        stillPaused.sampledAt = at(110)
        suite.expect(NowPlayingSnapshot.continues(paused, with: stillPaused), "a paused song read again says nothing new")
        var other = later
        other.title = "Other"
        suite.expect(!NowPlayingSnapshot.continues(old, with: other), "a new song publishes")

        var cover = old
        cover.artworkData = Data(repeating: 1, count: 100)
        var recover = cover
        var bytes = [UInt8](repeating: 1, count: 100)
        bytes[80] = 2
        recover.artworkData = Data(bytes)
        suite.expect(cover != recover, "covers are compared in full")

        let service = text("Sources/RyzenStatus/Services/NowPlaying/NowPlayingService.swift", suite)
        suite.expect(service.contains("if completedReadings == 0 { completedReadings = 1 }")
                     && !service.contains("completedReadings &+= 1"),
                     "the first reading is announced once, not every poll")
        suite.expect(service.contains("NowPlayingSnapshot.continues(snapshot, with: next)") && !service.contains("last.prefix(64)"),
                     "a reading publishes only what changed, and the cover decodes only when its bytes do")
        let radial = text("Sources/RyzenStatus/Services/RadialMenu/RadialNowPlayingService.swift", suite)
        suite.expect(radial.contains("$completedReadings"), "the radial menu still learns of the first reading")
    }

    private static func focusReaderLetsGo(_ suite: TestSuite) {
        let source = text("Sources/RyzenStatus/Services/Notch/NotchFocusService.swift", suite)
        suite.expect(source.contains("if data.isEmpty { handle.readabilityHandler = nil; return }")
                     && source.contains("(ended.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil"),
                     "the log reader drops its handler at the end of the stream and when the tool exits")
    }

    private static func menuBarWaitsForSomeone(_ suite: TestSuite) {
        let gate = NowPlayingMarqueeEngine.self
        suite.expect(gate.scrolls(setting: true, reduceMotion: false, itemVisible: true, sessionActive: true),
                     "the text scrolls when someone can see it")
        suite.expect(!gate.scrolls(setting: false, reduceMotion: false, itemVisible: true, sessionActive: true), "not when switched off")
        suite.expect(!gate.scrolls(setting: true, reduceMotion: true, itemVisible: true, sessionActive: true), "not under Reduce Motion")
        suite.expect(!gate.scrolls(setting: true, reduceMotion: false, itemVisible: false, sessionActive: true), "not when hidden")
        suite.expect(!gate.scrolls(setting: true, reduceMotion: false, itemVisible: true, sessionActive: false), "not when locked or asleep")

        let service = text("Sources/RyzenStatus/Services/NowPlaying/NowPlayingService.swift", suite)
        suite.expect(section(of: service, from: "private func poll()", to: "let now").contains("guard session.canPresent else { return }"),
                     "no poll while asleep or locked")
        suite.expect(service.contains("CGSSessionScreenIsLocked") && service.contains("fireDate = .distantFuture")
                     && service.contains("screensDidSleepNotification"),
                     "the session state is seeded at start and pauses the poll timer")
        suite.expect(service.contains("marqueeHoldWork?.cancel()"), "one marquee hold redraw at a time")
    }

    private static func automationOffTheMainThread(_ suite: TestSuite) {
        let service = text("Sources/RyzenStatus/Services/NowPlaying/NowPlayingService.swift", suite)
        suite.expect(section(of: service, from: "func requestAutomationAccess()", to: "\n    }\n")
            .contains("DispatchQueue.global(qos: .userInitiated)"),
                     "asking for consent never waits on the main thread")
        suite.expect(section(of: service, from: "func refreshAutomation(force", to: "func requestAutomationAccess()")
            .contains("scriptingQueue.async"),
                     "the permission check runs on the scripting queue")
        let scripting = text("Sources/RyzenStatus/Services/NowPlaying/NowPlayingScripting.swift", suite)
        suite.expect(scripting.contains("static func forgetAccess(for pid: Int32)"), "a recent answer can be forgotten")
        let music = text("Sources/RyzenStatus/UI/Notch/NotchMusicView.swift", suite)
        suite.expect(music.contains("refreshAutomation(force: true)"), "the refresh button always asks the system again")
        let controller = text("Sources/RyzenStatus/Services/NowPlaying/NowPlayingPopupController.swift", suite)
        suite.expect(!controller.contains("didMoveNotification"), "the detached window keeps its place when it closes, not on every move")
    }

    private static func capsuleCenterWhereItShows(_ suite: TestSuite) {
        let support = NotchCapsuleCenterSupport.self
        suite.expect(support.runsTimer(center: .song, running: true, suspended: false, capsuleShows: true),
                     "a floating capsule reads its middle")
        suite.expect(!support.runsTimer(center: .song, running: true, suspended: false, capsuleShows: false),
                     "a notch alone runs no timer")
        suite.expect(!support.runsTimer(center: .song, running: true, suspended: true, capsuleShows: true),
                     "nothing while the island is away")
        suite.expect(!support.runsTimer(center: .none, running: true, suspended: false, capsuleShows: true),
                     "nothing to show, nothing to read")
        let center = text("Sources/RyzenStatus/Services/Notch/NotchCapsuleCenter.swift", suite)
        suite.expect(!center.contains("DateFormatter()"), "the clock uses a format style")
        let notch = text("Sources/RyzenStatus/Services/Notch/NotchService.swift", suite)
        let sync = section(of: notch, from: "func syncWithPreferences()", to: "\n    }\n")
        if let guardRange = sync.range(of: "guard !suspended else"), let call = sync.range(of: "syncCapsuleCenter()") {
            suite.expect(guardRange.lowerBound < call.lowerBound, "a preference change while locked does not restart the timer")
        } else {
            suite.expect(false, "the preference sync guards the suspended island and syncs the capsule's middle")
        }
        suite.expect(section(of: notch, from: "private func syncCapsuleCenter()", to: "\n    }\n").contains("geometry.floats"),
                     "the timer follows the display style")

        var snapshot = SystemSnapshot()
        snapshot.gpuFan = 1200
        suite.expect(support.metric(.fanSpeed, snapshot: snapshot, unit: .celsius) == "GPU fan 1200 RPM",
                     "the fan reading says it is the GPU's")
        let german = FeatureStrings.notchCapsuleCenter(.de)
        suite.expect(support.metric(.fanSpeed, snapshot: snapshot, unit: .celsius, strings: german) == "GPU-Lüfter 1200 U/min",
                     "the readings follow the language")
    }

    private static func artworkDownloads(_ suite: TestSuite) {
        let source = text("Sources/RyzenStatus/Services/NowPlaying/NowPlayingAutomation.swift", suite)
        suite.expect(source.contains("lastMusicTrackID") && source.contains("lastSpotifyTrackID")
                     && !source.contains("lastTrackID =="),
                     "Music and Spotify keep their own cover")
        suite.expect(source.contains("timeoutInterval: 3") && !source.contains("Data(contentsOf:")
                     && source.contains("task.cancel()"),
                     "covers download with a bound and a cancelled late request")
    }

    private static func marqueeRestsQuietly(_ suite: TestSuite) {
        // A 72 pt line with a 32 pt gap at 26 pt/s: a 1.8 s rest, then 4 s of glide.
        let motion = NotchMarqueeMotion(lineWidth: 72, gap: 32, speed: 26, pause: 1.8)
        suite.expect(abs(motion.cycle - 5.8) < 1e-9 && abs(motion.restFraction - 1.8 / 5.8) < 1e-9,
                     "one turn is the rest plus the line and gap at its speed (\(motion.cycle))")
        let animation = motion.animation()
        let values = (animation.values ?? []).compactMap { ($0 as? NSNumber)?.doubleValue }
        let times = (animation.keyTimes ?? []).map(\.doubleValue)
        suite.expect(values == [0, 0, -104] && times.count == 3 && times[0] == 0
                     && abs(times[1] - 1.8 / 5.8) < 1e-9 && times[2] == 1,
                     "the line rests at its start, then moves one line and gap to where its copy began")
        suite.expect(animation.repeatCount == .infinity && animation.calculationMode == .linear
                     && animation.preferredFrameRateRange.maximum == 30 && animation.preferredFrameRateRange.minimum == 24,
                     "it glides steadily, for ever, at the thirty frames a second it always had, never below 24")
        let source = text("Sources/RyzenStatus/UI/Notch/NotchMarquee.swift", suite)
        suite.expect(!source.contains("TimelineView("), "no SwiftUI timeline redraws the line while it moves")
        suite.expect(NotchMarqueeMotion(lineWidth: 72, gap: 32, speed: 0, pause: 1.8).cycle.isFinite,
                     "a zero speed cannot make an endless turn")
    }

    private static func marqueeMovesItsLayer(_ suite: TestSuite) {
        let view = NotchMarqueeScrollView(rootView: AnyView(Text("CPU 9% · 58° · PPT 45W · GPU 42°").fixedSize()))
        view.frame = CGRect(x: 0, y: 0, width: 120, height: 16)
        view.layout()
        let motion = NotchMarqueeMotion(lineWidth: 200, gap: 32, speed: 26, pause: 1.8)
        let scroll = { view.hosting.layer?.animation(forKey: NotchMarqueeScrollView.scrollKey) }
        view.run(motion)
        suite.expect(scroll() == nil && view.running == motion,
                     "a line out of any window keeps its motion without running it")
        view.setVisible(true)
        let first = scroll() as? CAKeyframeAnimation
        suite.expect(first != nil && first?.keyPath == "transform.translation.x",
                     "on screen, the line's own layer carries the scroll")
        suite.expect(view.layer?.masksToBounds == true && view.layer?.mask is CAGradientLayer
                     && view.layer?.mask?.frame == view.bounds,
                     "the line is clipped to its room and fades at both edges")
        view.run(motion)
        suite.expect(scroll() === first, "a redraw with the same line keeps the scroll where it is")
        view.setVisible(false)
        suite.expect(scroll() == nil, "an island ordered out, hidden or covered keeps nothing running")
        view.run(NotchMarqueeMotion(lineWidth: 230, gap: 32, speed: 26, pause: 1.8))
        suite.expect(scroll() == nil, "a new line out of sight waits too")
        view.setVisible(true)
        let second = scroll() as? CAKeyframeAnimation
        suite.expect(second != nil && second !== first
                     && (second?.values?.last as? NSNumber)?.doubleValue == -262,
                     "back on screen, the newest line scrolls from its beginning")
        suite.expect(view.hitTest(CGPoint(x: 10, y: 8)) == nil, "the pointer goes to the strip under the line")

        // The scrolling copy never animates in SwiftUI; a reading drawn by
        // RollingDigitsText still rolls there, with the change it came in.
        let still = NotchMarqueeScrollView.stillTransaction
        suite.expect(still.animation == nil && still.disablesAnimations,
                     "both scrolling copies take a new reading with no SwiftUI animation, so nothing is drawn per frame")
        let marquee = text("Sources/RyzenStatus/UI/Notch/NotchMarquee.swift", suite)
        suite.expect(marquee.contains("hosting.rootView = Self.still(row)")
                     && marquee.contains("AnyView(row.transaction { $0 = stillTransaction })")
                     && !marquee.contains("@Published")
                     && marquee.contains(".animation(nil, value: scrolls)"),
                     "the scrolling copy never animates, and starting or stopping the scroll swaps lines at once")
        let capsule = text("Sources/RyzenStatus/UI/Notch/NotchCapsuleViews.swift", suite)
        suite.expect(capsule.contains("NotchMarquee(key: center) {")
                     && capsule.contains("RollingDigitsText(center, style: .font(CapsuleLayout.levelFont),")
                     && marquee.contains("rootView.environment(\\.rollingDigitsAnimation, animation)"),
                     "the capsule's reading rolls with Core Animation, scrolling or not")
    }

    private static func hiddenHoverSkipsFarMoves(_ suite: TestSuite) {
        let collapsed = CGRect(x: 860, y: 1050, width: 200, height: 30)
        let reach = NotchHiddenHover.reach(collapsed: collapsed, strip: CGRect(x: 840, y: 1056, width: 240, height: 24),
                                           window: CGRect(x: 700, y: 900, width: 520, height: 180),
                                           children: [CGRect(x: 1300, y: 1000, width: 40, height: 40)])
        let idle = NotchHiddenHover.Pending()
        suite.expect(NotchHiddenHover.skips(CGPoint(x: 2880, y: 500), reach: reach, pending: idle),
                     "a move on the other display, with nothing under way, skips the hover path")
        for point in [CGPoint(x: 960, y: 1070), CGPoint(x: 845, y: 1060), CGPoint(x: 710, y: 910),
                      CGPoint(x: 1320, y: 1020), CGPoint(x: 858, y: 1065)] {
            suite.expect(!NotchHiddenHover.skips(point, reach: reach, pending: idle),
                         "a move over the island, its strip, its window, a child or its margin is followed (\(point))")
        }
        // Ordered out on the first display, the window's old frame no longer
        // counts: a move there with the island following the pointer elsewhere skips.
        let away = NotchHiddenHover.reach(collapsed: CGRect(x: 2780, y: 1050, width: 200, height: 30), strip: nil,
                                          window: nil, children: [])
        suite.expect(NotchHiddenHover.skips(CGPoint(x: 710, y: 910), reach: away, pending: idle)
                     && !NotchHiddenHover.skips(CGPoint(x: 2880, y: 1060), reach: away, pending: idle),
                     "a hidden window's stale frame on another display does not widen the island's reach")
        let states: [WritableKeyPath<NotchHiddenHover.Pending, Bool>] = [\.inside, \.emphasized, \.suppressed,
            \.capture, \.captureControls, \.hoverWork, \.exitWatch]
        for state in states {
            var pending = idle
            pending[keyPath: state] = true
            suite.expect(!NotchHiddenHover.skips(CGPoint(x: 2880, y: 500), reach: reach, pending: pending),
                         "anything under way sends even a far move through the hover path (\(state))")
        }
    }

    private static func companionLoopsPace(_ suite: TestSuite) {
        func sameRate(_ a: CAFrameRateRange, _ b: CAFrameRateRange) -> Bool {
            a.minimum == b.minimum && a.maximum == b.maximum && a.preferred == b.preferred
        }
        let breath = CAKeyframeAnimation(keyPath: "transform")
        breath.loopsForever()
        suite.expect(breath.repeatCount == .infinity && sameRate(breath.preferredFrameRateRange, NotchMascotPace.loop)
                     && NotchMascotPace.loop.maximum == 30 && NotchMascotPace.loop.minimum == 24,
                     "a slow loop repeats for ever at thirty frames a second, never below the walk's 24")
        let flicker = CABasicAnimation(keyPath: "shadowRadius")
        flicker.loopsForever(paced: false)
        suite.expect(flicker.repeatCount == .infinity && sameRate(flicker.preferredFrameRateRange, CAFrameRateRange.default),
                     "a fast loop keeps the display's own rate")
        let group = CAAnimationGroup()
        group.animations = [CABasicAnimation(keyPath: "opacity"), CABasicAnimation(keyPath: "position")]
        group.loopsForever()
        suite.expect(group.animations?.allSatisfy { sameRate($0.preferredFrameRateRange, NotchMascotPace.loop) } == true,
                     "a group's own animations ask for the same pace")
        let folders = ["Sources/RyzenStatus/UI/Notch", "Sources/RyzenStatus/Services/Notch"]
        let mascot = folders.flatMap { folder in
            ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
                .filter { $0.hasPrefix("NotchMascot") && $0 != "NotchMascotPace.swift" }.map { "\(folder)/\($0)" }
        }
        let loose = mascot.filter { text($0, suite).contains("repeatCount = .infinity") }
        suite.expect(mascot.count > 20 && loose.isEmpty, "every endless companion loop chooses its pace (\(loose))")
        let signal = text("Sources/RyzenStatus/UI/Notch/NotchMascotSignalParts.swift", suite)
        suite.expect(signal.contains("move.preferredFrameRateRange = scale.preferredFrameRateRange"),
                     "a loop rebuilt around its centre keeps the pace it was given")
    }

    // MARK: Phase 3

    private static func accessibilityAndReduceMotion(_ suite: TestSuite) {
        let grid = text("Sources/RyzenStatus/UI/MenuPanel/CPUCoreGridView.swift", suite)
        suite.expect(grid.contains(".accessibilityLabel(threadName(core))") && grid.contains(".accessibilityLabel(smuName(core))"),
                     "each core ring has a name")
        suite.expect(!grid.contains("\"Thread %d") && !grid.contains("\"Core %d"), "the grid's words come from the strings")
        let amd = text("Sources/RyzenStatus/UI/MenuPanel/AmdControlSection.swift", suite)
        suite.expect(!amd.contains("Picker(\"\",") && amd.contains(".accessibilityLabel(help)"),
                     "every AMD picker and column toggle has a name")
        suite.expect(!amd.contains("Text(preset.rawValue)") && !amd.contains("\"Per-core voltage"),
                     "preset names and column help are localized")
        suite.expect(amd.contains("PanelInteractionState.shared.anchorScreen"), "the core list is capped against the panel's screen")
        let istats = text("Sources/RyzenStatus/UI/MenuPanel/IStatsPopoverWidgetsView.swift", suite)
        suite.expect(istats.contains(".accessibilityValue(value)"), "a donut reads as one gauge")
        let popup = text("Sources/RyzenStatus/UI/NowPlaying/NowPlayingPopupView.swift", suite)
        suite.expect(popup.contains(".accessibilityElement(children: .contain)") && popup.contains(".accessibilityActions {")
                     && popup.contains("Button(strings.lyricsTab)"),
                     "the popup's corner actions are reachable without hovering")
        let controller = text("Sources/RyzenStatus/Services/NowPlaying/NowPlayingPopupController.swift", suite)
        suite.expect(section(of: controller, from: "private func animatePopoverFrame", to: "let timer = Timer")
            .contains("accessibilityDisplayShouldReduceMotion") && !controller.contains("120 Hz"),
                     "the popup snaps between layouts under Reduce Motion")
        let renderer = text("Sources/RyzenStatus/App/MenuBarRenderer.swift", suite)
        suite.expect(!renderer.contains("\"CPU Power\"") && !renderer.contains("(2-Line)\""), "menu bar metric names are localized")
        let system = text("Sources/RyzenStatus/UI/MenuPanel/SystemSection.swift", suite)
        suite.expect(!system.contains("\"Per-Core Grid\"") && !system.contains("return \"LOAD\""), "the grid's toggle and mode are localized")
        let capsule = text("Sources/RyzenStatus/Core/NotchCapsuleCenterStrings.swift", suite)
        suite.expect(!capsule.contains(": String = \""), "no capsule string falls back to English")
        let spectrum = text("Sources/RyzenStatus/UI/Notch/NotchSpectrumBars.swift", suite)
        suite.expect(spectrum.contains("waveLine.shadowPath ="), "the wave's shadow has a path")
    }

    private static func permissionRepair(_ suite: TestSuite) {
        let repair = text("Sources/RyzenStatus/Services/PermissionRepair.swift", suite)
        suite.expect(repair.contains("auth_value = 2") && repair.contains("csreq IS NOT NULL AND length(csreq) > 0"),
                     "repair only re-ties permissions already allowed and already tied to a signature")
        suite.expect(!repair.contains("INSERT") && !repair.contains("DELETE"), "repair never adds or removes a permission")
        suite.expect(!PermissionRepair.services.contains("kTCCServiceAccessibility")
                     && !PermissionRepair.services.contains("kTCCServiceScreenCapture"),
                     "the system database's services are left to their own path")
        for language in AppLanguage.allCases {
            let strings = FeatureStrings.permissionRepair(language)
            let texts = [strings.title, strings.description, strings.button, strings.repairedFormat, strings.nothingToRepair,
                         strings.needsFullDiskAccess, strings.openFullDiskAccess, strings.failed, strings.relaunch]
            suite.expect(texts.allSatisfy { !$0.isEmpty } && specifiers(strings.repairedFormat) == ["d"],
                         "permission repair strings are filled in \(language.rawValue)")
        }
    }

    private static func localizedStrings(_ suite: TestSuite) {
        for language in AppLanguage.allCases {
            let code = language.rawValue
            let inspector = FeatureStrings.processInspector(language)
            let inspectorTexts = [inspector.windowTitleFormat, inspector.pidFormat, inspector.leakTitle, inspector.leakDetail,
                                  inspector.cpuLoad, inspector.residentMemory, inspector.networkIO, inspector.networkIdle,
                                  inspector.executablePath, inspector.pathUnavailable, inspector.copied, inspector.copyPath,
                                  inspector.revealInFinder, inspector.processRole, inspector.done, inspector.terminate,
                                  inspector.forceQuitTitleFormat, inspector.forceQuitMessageFormat, inspector.cancel,
                                  inspector.forceQuit, inspector.terminateFailed, inspector.categorySystem,
                                  inspector.categoryApp, inspector.categoryHelper, inspector.categoryBackground,
                                  inspector.categoryDeveloper, inspector.categorySecurity, inspector.roleSystem,
                                  inspector.roleApp, inspector.roleBackground]
            suite.expect(inspectorTexts.allSatisfy { !$0.isEmpty }, "process inspector strings are filled in \(code)")
            suite.expect(specifiers(inspector.windowTitleFormat) == ["@", "d"] && specifiers(inspector.pidFormat) == ["d"]
                         && specifiers(inspector.forceQuitTitleFormat) == ["@"]
                         && specifiers(inspector.forceQuitMessageFormat) == ["d"],
                         "process inspector formats keep their arguments in \(code)")

            let extras = FeatureStrings.notchIslandExtras(language)
            suite.expect(![extras.thermalAlert, extras.powerLimitAlert, extras.powerHighAlert, extras.fanAlert]
                .contains(where: \.isEmpty), "hardware alert titles are filled in \(code)")
            let atLimit = extras.powerDetail(.atLimit, watts: 140, reading: .init(watts: 140, limit: 142))
            suite.expect(atLimit.contains("140") && atLimit.contains("142") && atLimit.hasSuffix("W"),
                         "the limit notice shows both numbers in \(code)")

            let strings = Strings.localized(language)
            suite.expect(![strings.cpuPowerMetricTitle, strings.gpuPowerMetricTitle, strings.cpuTempPowerMetricTitle,
                           strings.gpuTempPowerMetricTitle].contains(where: \.isEmpty),
                         "menu bar metric names are filled in \(code)")

            let amd = FeatureStrings.amdPower(language)
            suite.expect(![amd.gridFavorite, amd.gridParked, amd.gridLoad, amd.perCoreGrid, amd.pmVoltageHelp,
                           amd.pmC0Help, amd.pmCC6Help, amd.presetEco, amd.presetBalance, amd.presetPerformance,
                           amd.presetExtreme].contains(where: \.isEmpty),
                         "AMD grid and panel words are filled in \(code)")
            suite.expect(specifiers(amd.gridThreadFormat) == ["d"] && specifiers(amd.gridCoreFormat) == ["d"]
                         && specifiers(amd.gridLoadValueFormat) == ["f", "f"] && specifiers(amd.gridC6Format) == ["d"]
                         && specifiers(amd.gridClockValueFormat) == ["f"]
                         && specifiers(amd.l3HelpFormat) == ["d", "f", "f", "f", "f", "f"],
                         "AMD grid formats keep their arguments in \(code)")
            suite.expect(Set(AMDPowerPreset.allCases.map(amd.presetTitle)).count == AMDPowerPreset.allCases.count,
                         "preset names are distinct in \(code)")

            let capsule = FeatureStrings.notchCapsuleCenter(language)
            suite.expect(![capsule.carousel, capsule.cpuPower, capsule.peakFrequency, capsule.fanSpeed].contains(where: \.isEmpty),
                         "capsule center names are filled in \(code)")
            suite.expect(specifiers(capsule.boostReading) == ["f"] && specifiers(capsule.clockReading) == ["f"]
                         && specifiers(capsule.fanReading) == ["f"],
                         "capsule readings keep their arguments in \(code)")
        }
        let english = FeatureStrings.processInspector(.enUS)
        suite.expect(String(format: english.windowTitleFormat, "Finder", 42) == "Process Inspector — Finder (42)",
                     "the window title names the process")
    }

    // MARK: Helpers

    /// A source file relative to the repository root; one that cannot be
    /// read fails the run instead of letting the checks pass on nothing.
    private static func text(_ path: String, _ suite: TestSuite) -> String {
        let source = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        suite.expect(!source.isEmpty, "\(path) is readable")
        return source
    }

    /// The text from `start` up to the first `end` after it, or empty.
    private static func section(of source: String, from start: String, to end: String) -> String {
        guard let open = source.range(of: start) else { return "" }
        let rest = source[open.upperBound...]
        let close = rest.range(of: end)?.lowerBound ?? rest.endIndex
        return String(rest[..<close])
    }

    /// The conversion letters of a format string, `%%` skipped.
    private static func specifiers(_ format: String) -> [String] {
        var result: [String] = []
        var index = format.startIndex
        while index < format.endIndex {
            guard format[index] == "%" else { index = format.index(after: index); continue }
            index = format.index(after: index)
            if index < format.endIndex, format[index] == "%" { index = format.index(after: index); continue }
            while index < format.endIndex {
                let character = format[index]
                index = format.index(after: index)
                if character.isLetter || character == "@" { result.append(String(character)); break }
            }
        }
        return result
    }
}
