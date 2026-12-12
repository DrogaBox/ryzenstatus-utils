// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// Reads `pmset -g log` and `pmset -g assertions` (neither needs root) and
/// answers two questions: does this Mac sleep, and if it wakes, why.
///
/// Three rules keep it honest. With no `Sleep` entry in the window there are
/// no wake reasons to show: the answer is what kept the Mac awake. `Wake
/// Requests` are scheduled intentions, never counted as wakes. The reason is
/// the text after "due to", never the bracketed power-state code.
enum SleepWakeDiagnostics {
    static let window: TimeInterval = 7 * 24 * 3600
    static let shortSleep: TimeInterval = 60

    /// Assertion types that keep the system from idle or forced sleep.
    static let sleepPreventingTypes: Set<String> = [
        "PreventUserIdleSystemSleep", "PreventSystemSleep", "NoIdleSleepAssertion",
    ]

    struct Wake: Equatable, Sendable {
        let date: Date
        let dark: Bool
        /// First word after "due to" with any "/detail" removed (XHC, RTC, EC.SleepTimer).
        let reason: String
        let seconds: Int?
    }

    struct Holder: Equatable, Sendable {
        let process: String
        /// Seconds held in the window, plus the age of a hold still active now.
        let seconds: Int
        let isAudio: Bool
        let activeNow: Bool
    }

    struct Summary: Equatable, Sendable {
        var windowStart: Date
        var windowEnd: Date
        /// When the log's first entry is; later than `windowStart` on a young log.
        var coveredFrom: Date?
        var sleeps: Int = 0
        var wakes: [Wake] = []
        var sleepDurations: [TimeInterval] = []
        var failures: [String] = []
        var wakeRequests = 0
        var boots = 0
        var holders: [Holder] = []
        /// Minutes of the system sleep timer (`pmset -g`'s "sleep"); 0 = never.
        var sleepTimerMinutes: Int?

        var fullWakes: Int { wakes.filter { !$0.dark }.count }
        var darkWakes: Int { wakes.filter(\.dark).count }
        var shortSleeps: Int { sleepDurations.filter { $0 < SleepWakeDiagnostics.shortSleep }.count }
        var darkWakeSeconds: Int { wakes.filter(\.dark).compactMap(\.seconds).reduce(0, +) }

        /// Wake reasons, most frequent first.
        var reasons: [(reason: String, count: Int)] {
            var counts: [String: Int] = [:]
            var order: [String] = []
            for wake in wakes {
                if counts[wake.reason] == nil { order.append(wake.reason) }
                counts[wake.reason, default: 0] += 1
            }
            return order.map { ($0, counts[$0]!) }
                .enumerated()
                .sorted { ($1.element.1, $0.offset) < ($0.element.1, $1.offset) }
                .map(\.element)
        }

        /// The log reaches back the whole window (within a few hours).
        var coversWindow: Bool {
            guard let coveredFrom else { return false }
            return coveredFrom.timeIntervalSince(windowStart) < 12 * 3600
        }
    }

    enum Status: Equatable, Sendable {
        case noLog
        case neverSlept
        case failures(count: Int)
        case wakesOften(count: Int, topReason: String)
        case normal
    }

    static func status(_ summary: Summary) -> Status {
        if summary.coveredFrom == nil { return .noLog }
        if !summary.failures.isEmpty { return .failures(count: summary.failures.count) }
        if summary.sleeps == 0 && summary.wakes.isEmpty { return .neverSlept }
        let days = max(1, summary.windowEnd.timeIntervalSince(summary.coveredFrom ?? summary.windowStart) / 86_400)
        if Double(summary.wakes.count) / days > 12, let top = summary.reasons.first {
            return .wakesOften(count: summary.wakes.count, topReason: top.reason)
        }
        return .normal
    }

    static func level(_ status: Status) -> SystemCheckLevel {
        switch status {
        case .noLog: return .info
        case .normal: return .good
        case .neverSlept, .wakesOften: return .check
        case .failures: return .problem
        }
    }

    // MARK: - pmset -g log

    /// One timestamped row: "YYYY-MM-DD HH:MM:SS ±ZZZZ Domain<pad>\tMessage\tDuration\tDelay".
    struct Row: Equatable {
        let date: Date
        let domain: String
        let message: String
        let duration: String
    }

    static func summarize(log: String, assertions: String = "", settings: String = "", now: Date) -> Summary {
        let start = now.addingTimeInterval(-window)
        var summary = Summary(windowStart: start, windowEnd: now)
        summary.sleepTimerMinutes = sleepTimer(settings)
        var pendingSleep: Date?
        var held: [String: Int] = [:]
        var audio: Set<String> = []

        for line in log.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let row = row(line) else { continue }
            if summary.coveredFrom == nil || row.date < summary.coveredFrom! { summary.coveredFrom = row.date }
            guard row.date >= start, row.date <= now else { continue }
            switch row.domain {
            case "Sleep":
                summary.sleeps += 1
                pendingSleep = row.date
            case "Wake", "DarkWake":
                let wake = Wake(date: row.date, dark: row.domain == "DarkWake",
                                reason: wakeReason(row.message),
                                seconds: seconds(in: row.message) ?? seconds(in: row.duration))
                summary.wakes.append(wake)
                if let slept = pendingSleep {
                    summary.sleepDurations.append(row.date.timeIntervalSince(slept))
                    pendingSleep = nil
                }
            case "Wake Requests":
                summary.wakeRequests += 1
            case "Failure":
                summary.failures.append(row.message.trimmingCharacters(in: .whitespaces))
            case "Start":
                summary.boots += 1
            case "Assertions":
                if let hold = assertionRelease(row) {
                    held[hold.process, default: 0] += hold.seconds
                    if hold.isAudio { audio.insert(hold.process) }
                }
            default:
                if row.message.contains("Sleep failure") {
                    summary.failures.append(row.message.trimmingCharacters(in: .whitespaces))
                }
            }
        }

        var active: Set<String> = []
        for hold in currentHolds(assertions) {
            held[hold.process, default: 0] += hold.seconds
            active.insert(hold.process)
            if hold.isAudio { audio.insert(hold.process) }
        }
        summary.holders = held
            .map { Holder(process: $0.key, seconds: $0.value, isAudio: audio.contains($0.key), activeNow: active.contains($0.key)) }
            .sorted { ($0.seconds, $1.process) > ($1.seconds, $0.process) }
        return summary
    }

    /// "2026-12-01 21:11:56 -0300" parsed by position: the log has tens of
    /// thousands of rows and a DateFormatter per row costs more than the rest.
    static func timestamp(_ stamp: Substring.UTF8View) -> Date? {
        let bytes = Array(stamp.prefix(25))
        guard bytes.count == 25, bytes[4] == 0x2D, bytes[7] == 0x2D, bytes[10] == 0x20,
              bytes[13] == 0x3A, bytes[16] == 0x3A, bytes[19] == 0x20,
              bytes[20] == 0x2B || bytes[20] == 0x2D else { return nil }
        func number(_ from: Int, _ count: Int) -> Int? {
            var value = 0
            for byte in bytes[from..<(from + count)] {
                guard byte >= 0x30, byte <= 0x39 else { return nil }
                value = value * 10 + Int(byte - 0x30)
            }
            return value
        }
        guard let year = number(0, 4), let month = number(5, 2), let day = number(8, 2),
              let hour = number(11, 2), let minute = number(14, 2), let second = number(17, 2),
              let zoneHours = number(21, 2), let zoneMinutes = number(23, 2),
              (1...12).contains(month), (1...31).contains(day) else { return nil }
        // Days from 1970-01-01 to the civil date (Howard Hinnant's algorithm).
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146_097 + doe - 719_468
        let zone = (zoneHours * 3600 + zoneMinutes * 60) * (bytes[20] == 0x2D ? -1 : 1)
        let epoch = days * 86_400 + hour * 3600 + minute * 60 + second - zone
        return Date(timeIntervalSince1970: TimeInterval(epoch))
    }

    static func row(_ line: Substring) -> Row? {
        // "2026-12-01 21:11:56 -0300 " is 26 characters.
        guard line.utf8.count > 26, let first = line.utf8.first, first >= 0x30, first <= 0x39,
              let date = timestamp(line.utf8) else { return nil }
        let rest = line.dropFirst(26)
        let fields = rest.split(separator: "\t", omittingEmptySubsequences: false)
        guard let head = fields.first else { return nil }
        var domain = head.trimmingCharacters(in: .whitespaces)
        var message = fields.count > 1 ? String(fields[1]).trimmingCharacters(in: .whitespaces) : ""
        // Older logs put a space, not a tab, after the domain.
        if fields.count == 1 {
            let parts = head.split(separator: " ", maxSplits: 1)
            domain = parts.first.map(String.init) ?? ""
            message = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""
            if domain == "Wake", message.hasPrefix("Requests") {
                domain = "Wake Requests"
                message = String(message.dropFirst("Requests".count)).trimmingCharacters(in: .whitespaces)
            }
        }
        let duration = fields.count > 2 ? String(fields[2]).trimmingCharacters(in: .whitespaces) : ""
        return Row(date: date, domain: domain, message: message, duration: duration)
    }

    static func wakeReason(_ message: String) -> String {
        guard let range = message.range(of: "due to ") else { return "?" }
        var text = message[range.upperBound...]
        if let using = text.range(of: " Using") { text = text[..<using.lowerBound] }
        let word = text.split(separator: " ").first.map(String.init) ?? ""
        let reason = word.split(separator: "/").first.map(String.init) ?? word
        return reason.isEmpty ? "?" : reason
    }

    /// "3 secs" anywhere in the text.
    static func seconds(in text: String) -> Int? {
        guard let range = text.range(of: #"([0-9]+) secs?"#, options: .regularExpression) else { return nil }
        return Int(text[range].split(separator: " ").first ?? "")
    }

    /// "HH:MM:SS" with hours that may pass 24.
    static func clock(_ text: Substring) -> Int? {
        let parts = text.split(separator: ":")
        guard parts.count == 3, let h = Int(parts[0]), let m = Int(parts[1]), let s = Int(parts[2]) else { return nil }
        return h * 3600 + m * 60 + s
    }

    struct Hold: Equatable {
        let process: String
        let type: String
        let seconds: Int
        let isAudio: Bool
    }

    /// An assertion that ended in the window and how long it was held:
    /// "PID 237(coreaudiod) Released PreventUserIdleSystemSleep "name" 00:09:32 id:…".
    static func assertionRelease(_ row: Row) -> Hold? {
        let message = row.message
        guard message.hasPrefix("PID "),
              let open = message.firstIndex(of: "("),
              let close = message[open...].range(of: ") ")?.lowerBound else { return nil }
        let process = String(message[message.index(after: open)..<close])
        let words = message[message.index(close, offsetBy: 2)...].split(separator: " ", maxSplits: 2)
        guard words.count >= 2 else { return nil }
        let action = words[0]
        let type = String(words[1])
        guard ["Released", "TurnedOff", "ClientDied", "TimedOut"].contains(action),
              sleepPreventingTypes.contains(type) else { return nil }
        // The held time is the last HH:MM:SS before "id:".
        let tail = words.count > 2 ? words[2] : ""
        let beforeID = tail.range(of: " id:").map { tail[..<$0.lowerBound] } ?? tail
        let held = beforeID.split(separator: " ").last.flatMap(clock) ?? 0
        return Hold(process: process, type: type, seconds: held, isAudio: isAudioName(String(tail)))
    }

    static func isAudioName(_ text: String) -> Bool {
        text.contains("com.apple.audio.") || text.contains("EngineOutput")
    }

    // MARK: - pmset -g assertions

    /// Holds active now: "pid 9358(Claude): [0x…] 12:38:22 NoIdleSleepAssertion named: "Electron"".
    static func currentHolds(_ text: String) -> [Hold] {
        text.split(separator: "\n").compactMap { line -> Hold? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("pid "),
                  let open = trimmed.firstIndex(of: "("),
                  let close = trimmed[open...].range(of: "):")?.lowerBound else { return nil }
            let process = String(trimmed[trimmed.index(after: open)..<close])
            let rest = trimmed[trimmed.index(close, offsetBy: 2)...].split(separator: " ")
            guard let typeIndex = rest.firstIndex(where: { sleepPreventingTypes.contains(String($0)) }) else { return nil }
            let age = rest[..<typeIndex].compactMap(clock).first ?? 0
            return Hold(process: process, type: String(rest[typeIndex]), seconds: age, isAudio: isAudioName(trimmed))
        }
    }

    // MARK: - pmset -g

    /// " sleep                10 (sleep prevented by …)" → 10.
    static func sleepTimer(_ text: String) -> Int? {
        for line in text.split(separator: "\n") {
            let words = line.split(separator: " ", omittingEmptySubsequences: true)
            if words.count >= 2, words[0] == "sleep", let minutes = Int(words[1]) { return minutes }
        }
        return nil
    }
}
