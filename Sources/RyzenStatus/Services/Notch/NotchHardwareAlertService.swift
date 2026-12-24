// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Combine
import Foundation

/// The rules behind the hardware alerts, kept pure for the tests.
enum NotchHardwareAlertSupport {
    /// Readings in a row at or past `trigger`; one below `release` resets.
    static func nextStreak(_ streak: Int, value: Double, trigger: Double, release: Double) -> Int {
        if value >= trigger { return streak + 1 }
        return value < release ? 0 : streak
    }

    /// The island's hot-CPU and high-power marks are the ones set in Monitor > Alerts (the CPU
    /// temperature and CPU power limits), so one number means "too hot" everywhere in the
    /// app, whether or not the Monitor notification itself is on. The alert clears 7 °C or
    /// 10 W below its mark.
    static func thermalMarks(_ defaults: UserDefaults) -> (trigger: Double, release: Double) {
        let limit = Defaults.sanitizedPercent(defaults.integer(forKey: DefaultsKey.monitorAlertCPUTemperatureThreshold),
                                              fallback: 90, range: 70...105)
        return (Double(limit), Double(limit) - 7)
    }

    static func powerMarks(_ defaults: UserDefaults) -> (trigger: Double, release: Double) {
        let limit = Defaults.sanitizedMonitorAlertCPUPowerThreshold(
            defaults.integer(forKey: DefaultsKey.monitorAlertCPUPowerThreshold))
        return (Double(limit), Double(limit) - 10)
    }

    static func cooledDown(_ last: Date?, now: Date, cooldown: TimeInterval) -> Bool {
        last.map { now.timeIntervalSince($0) >= cooldown } ?? true
    }

    /// A stretch of high readings speaks once. It is over only after this long
    /// below the release mark: a long build drops for a minute or two while it
    /// links or runs on one core, and that is still the same build. A new
    /// job later in the day speaks again.
    static let quietAfter: TimeInterval = 180

    /// What was already said in the current stretch: a temperature, or a
    /// `PowerLevel`. Nil once it is over.
    struct Stretch<Level: Equatable>: Equatable {
        var spoken: Level?
        var calmSince: Date?

        /// The stretch after one reading, over once calm has lasted `quietAfter`.
        func after(calm: Bool, now: Date) -> Stretch {
            guard calm, spoken != nil else { return Stretch(spoken: spoken, calmSince: nil) }
            let since = calmSince ?? now
            return now.timeIntervalSince(since) >= quietAfter ? Stretch() : Stretch(spoken: spoken, calmSince: since)
        }
    }

    /// A CPU this much hotter than the last notice speaks again in the same stretch.
    static let hotterStep: Double = 5

    struct HeatTrack: Equatable {
        var streak = 0
        var stretch = Stretch<Double>()
        /// Three hot readings in a row that were not told yet.
        var due: Bool { streak >= 3 }

        /// After a notice the count starts over, toward a hotter mark.
        mutating func spoke(_ temperature: Double) {
            streak = 0
            stretch = Stretch(spoken: temperature)
        }
    }

    static func track(_ track: HeatTrack, temperature: Double, marks: (trigger: Double, release: Double),
                      now: Date) -> HeatTrack {
        var next = track
        next.stretch = track.stretch.after(calm: temperature < marks.release, now: now)
        if let spoken = next.stretch.spoken {
            let hotter = max(marks.trigger, spoken + hotterStep)
            next.streak = nextStreak(track.streak, value: temperature, trigger: hotter, release: hotter)
        } else {
            next.streak = nextStreak(track.streak, value: temperature, trigger: marks.trigger, release: marks.release)
        }
        return next
    }

    enum PowerLevel: Equatable {
        /// At the person's own mark, below the PPT limit or with it unknown.
        case high
        /// At the person's own mark and at the processor's PPT limit too.
        case atLimit
    }

    /// From this share of the PPT limit up, the power is at the limit.
    static let limitShare: Double = 0.97

    /// A power and the PPT limit it is compared with.
    struct LimitReading: Equatable {
        let watts: Double
        let limit: Double
        var isAtLimit: Bool { watts >= limit * limitShare }
    }

    /// The table's own PPT value against its limit, both from one reading.
    /// Without the value the socket power takes its place, and without a limit
    /// in the table the last one known does. Nil while no limit was ever read.
    static func limitReading(value: Double?, limit: Double?, socket: Double, lastLimit: Double?) -> LimitReading? {
        func valid(_ watts: Double?) -> Double? { watts.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } }
        if let limit = valid(limit) { return LimitReading(watts: valid(value) ?? socket, limit: limit) }
        return lastLimit.map { LimitReading(watts: socket, limit: $0) }
    }

    struct PowerTrack: Equatable {
        var markStreak = 0
        var limitStreak = 0
        var stretch = Stretch<PowerLevel>()

        /// What to say now, if anything. "High" waits while readings at the
        /// limit are being counted, so a quick rise speaks once, and the limit
        /// speaks once more after "high", never the other way round.
        var due: PowerLevel? {
            if limitStreak >= 3 { return stretch.spoken == .atLimit ? nil : .atLimit }
            return markStreak >= 3 && limitStreak == 0 && stretch.spoken == nil ? .high : nil
        }

        mutating func spoke(_ level: PowerLevel) { stretch = Stretch(spoken: level) }
    }

    /// The mark decides when to speak, on the socket power; the limit only
    /// decides what to call it, so below the mark nothing is ever said.
    static func track(_ track: PowerTrack, power: Double, marks: (trigger: Double, release: Double),
                      reading: LimitReading?, now: Date) -> PowerTrack {
        var next = track
        next.markStreak = nextStreak(track.markStreak, value: power, trigger: marks.trigger, release: marks.release)
        next.limitStreak = power >= marks.trigger && reading?.isAtLimit == true ? track.limitStreak + 1 : 0
        next.stretch = track.stretch.after(calm: power < marks.release, now: now)
        return next
    }

    /// What the stall rule remembers about one fan header.
    struct FanTrack: Equatable {
        var turningSince: Date?
        /// Seen turning steadily: only such a fan can stall. An empty header
        /// can pick up a stray reading now and then, never a steady one.
        var proven = false
        var stoppedSince: Date?
    }

    /// Below this a reading is noise, not a turning fan.
    static let turningRPM: UInt64 = 200
    static let provenAfter: TimeInterval = 10
    static let stalledAfter: TimeInterval = 6

    /// The track after one reading. Times, not reading counts: the fan poll
    /// and the monitor run at their own rates, so one stray value can be seen
    /// several times in a row. A fan whose duty is zero was stopped on
    /// purpose (a zero-RPM curve point, a manual 0 %) and never counts.
    static func track(_ track: FanTrack, rpm: UInt64, driven: Bool, now: Date) -> FanTrack {
        var next = track
        if rpm >= turningRPM {
            next.turningSince = next.turningSince ?? now
            next.stoppedSince = nil
            if let since = next.turningSince, now.timeIntervalSince(since) >= provenAfter { next.proven = true }
        } else {
            next.turningSince = nil
            next.stoppedSince = rpm == 0 && driven ? (next.stoppedSince ?? now) : nil
        }
        return next
    }

    /// A fan that turned steadily and has read zero, while driven, for a while.
    static func stalls(_ track: FanTrack, now: Date) -> Bool {
        guard track.proven, let since = track.stoppedSince else { return false }
        return now.timeIntervalSince(since) >= stalledAfter
    }
}

/// Thermal, PPT power and fan stall alerts through the Dynamic Island.
/// Runs only while the island can show: the island stops it on suspend.
final class NotchHardwareAlertService {
    static let shared = NotchHardwareAlertService()

    private var subscription: AnyCancellable?
    private var heat = NotchHardwareAlertSupport.HeatTrack()
    private var power = NotchHardwareAlertSupport.PowerTrack()
    private var lastPowerLimit: Double?
    private var lastThermalAlert: Date?
    private var lastPowerAlert: Date?
    private var lastFanAlert: Date?
    private var fanTracks: [Int: NotchHardwareAlertSupport.FanTrack] = [:]
    /// The least time between two notices of the same kind.
    private let cooldown: TimeInterval = 35

    private init() {}

    func start() {
        guard subscription == nil else { return }
        subscription = SystemMonitor.shared.$snapshot
            .receive(on: DispatchQueue.main)
            .sink { [weak self] snapshot in
                self?.evaluate(snapshot)
            }
    }

    func stop() {
        subscription?.cancel()
        subscription = nil
        // What was said stays said: unlocking the screen does not repeat it.
        heat.streak = 0
        heat.stretch.calmSince = nil
        power.markStreak = 0
        power.limitStreak = 0
        power.stretch.calmSince = nil
        fanTracks = [:]
    }

    /// Each alert stamps its cooldown and plays its sound only once the
    /// island has taken it: a refused alert stays silent and can fire again.
    private func evaluate(_ snapshot: SystemSnapshot) {
        guard UserDefaults.standard.bool(forKey: DefaultsKey.notchHardwareAlertsEnabled) else { return }
        let now = Date()
        let text = FeatureStrings.notchIslandExtras(L10n.shared.language)

        if let temp = snapshot.cpuTemperature {
            let marks = NotchHardwareAlertSupport.thermalMarks(.standard)
            heat = NotchHardwareAlertSupport.track(heat, temperature: temp, marks: marks, now: now)
            let unit = TemperatureUnit(rawValue: UserDefaults.standard.string(forKey: DefaultsKey.temperatureUnit) ?? "")
                ?? .celsius
            if heat.due,
               NotchHardwareAlertSupport.cooledDown(lastThermalAlert, now: now, cooldown: cooldown),
               NotchService.shared.show(NotchNotice(event: .hardwareAlert, title: text.thermalAlert,
                                                    detail: MetricFormat.temperature(temp, unit: unit),
                                                    symbol: "flame.fill", mascot: .surprised)) {
                lastThermalAlert = now
                heat.spoke(temp)
                NotchSoundCueService.shared.play(.error)
            }
        }

        if let watts = snapshot.cpuPower {
            // The read that brought this power decoded the table too: nothing
            // is asked of the kext here.
            let box = ProcessorModel.shared.pmTableBox
            let summary = box.decoded?.summary
            let fresh = box.ageMs().map { AMDSmuPMTable.isFresh(ageMs: $0) } ?? false
            let reading = NotchHardwareAlertSupport.limitReading(value: fresh ? summary?.pptValueW.map { Double($0) } : nil,
                                                                 limit: summary?.pptLimitW.map { Double($0) },
                                                                 socket: watts, lastLimit: lastPowerLimit)
            lastPowerLimit = reading?.limit
            power = NotchHardwareAlertSupport.track(power, power: watts,
                                                    marks: NotchHardwareAlertSupport.powerMarks(.standard),
                                                    reading: reading, now: now)
            if let level = power.due,
               NotchHardwareAlertSupport.cooledDown(lastPowerAlert, now: now, cooldown: cooldown),
               NotchService.shared.show(NotchNotice(event: .hardwareAlert,
                                                    title: level == .atLimit ? text.powerLimitAlert : text.powerHighAlert,
                                                    detail: text.powerDetail(level, watts: watts, reading: reading),
                                                    symbol: "bolt.fill", mascot: .surprised)) {
                lastPowerAlert = now
                power.spoke(level)
                NotchSoundCueService.shared.play(.context)
            }
        }

        evaluateFans(snapshot: snapshot, now: now, text: text)
    }

    /// A fan that turned steadily and has read zero for a while, while driven
    /// and with the CPU hot. The readings come from the fan controller, and
    /// only while its poll runs (a fan view open, a manual fan): a stale list
    /// is never trusted. Hidden fans are left out.
    private func evaluateFans(snapshot: SystemSnapshot, now: Date, text: NotchIslandExtrasStrings) {
        // The sink delivers on the main queue, where the controller lives.
        let live: (fans: [FanState], packageTemp: Double)? = MainActor.assumeIsolated {
            let controller = FanCurveController.shared
            guard let packageTemp = controller.lastPackageTempC, packageTemp > 0 else { return nil }
            return (controller.fans.filter { !$0.isHidden && $0.rpmValid }, packageTemp)
        }
        guard let live else { return }
        let fans = live.fans
        for fan in fans {
            fanTracks[fan.id] = NotchHardwareAlertSupport.track(fanTracks[fan.id] ?? .init(), rpm: fan.rpm,
                                                                driven: fan.throttlePWM > 0, now: now)
        }
        let temp = snapshot.cpuTemperature ?? live.packageTemp
        guard temp >= 72,
              let fan = fans.first(where: { fanTracks[$0.id].map { NotchHardwareAlertSupport.stalls($0, now: now) } ?? false }),
              NotchHardwareAlertSupport.cooledDown(lastFanAlert, now: now, cooldown: cooldown * 1.5) else { return }
        let name = fan.customName.flatMap { $0.isEmpty ? nil : $0 } ?? fan.name
        if NotchService.shared.show(NotchNotice(event: .hardwareAlert, title: text.fanAlert,
                                                detail: name + " · 0 RPM",
                                                symbol: "fanblades.slash", mascot: .confused)) {
            lastFanAlert = now
            NotchSoundCueService.shared.play(.error)
        }
    }
}
