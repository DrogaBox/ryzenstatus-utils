// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Darwin
import Foundation

/// One row of the live process list: either a single process, or - when
/// grouping is on - a responsible app with every helper process it owns
/// folded into it (`groupedCount > 1`).
struct KillProcessEntry: Identifiable, Equatable {
    let pid: pid_t
    let ppid: pid_t
    let name: String
    let path: String
    let cpuPercent: Double
    let memoryBytes: Double
    let isRegularApp: Bool
    let bundleURL: URL?
    let groupedCount: Int
    let isProtected: Bool
    /// Kernel start time in microseconds. A PID alone is reusable and is not a
    /// safe identity for a destructive action confirmed from an old row.
    let startedAt: UInt64?

    var id: pid_t { pid }
}

/// Lists every running process (via `ps`, the same source
/// `ProcessUsageService` uses for the resource breakdown) and kills,
/// force-kills, restarts, or tears down whole process trees. Backs both the
/// Kill Process settings page and its Command Bar rows, which share this
/// service's cache instead of shelling out twice.
final class KillProcessService: ObservableObject {
    static let shared = KillProcessService()

    enum SortBy: String {
        case cpu, memory, name, pid
    }

    private enum DirectKillResult {
        case killed, alreadyGone, needsAdmin, failed, stale
    }

    private struct KillTarget {
        let pid: pid_t
        let startedAt: UInt64
    }

    /// What a round of kills left. `refused` holds the processes macOS would
    /// not stop, or that outlived a forced kill. One that was only asked to
    /// quit may still be saving, and a password prompt that was turned down is
    /// a choice, so neither counts.
    private struct KillOutcome {
        var removed = Set<pid_t>()
        var refused: [KillTarget] = []
    }

    private struct AdminKillTarget {
        let target: KillTarget
        let startDescription: String
    }

    @Published private(set) var entries: [KillProcessEntry] = []
    @Published var query: String = ""
    @Published private(set) var sortBy: SortBy
    @Published private(set) var sortAscending: Bool
    @Published private(set) var groupRelated: Bool
    @Published private(set) var isRefreshing = false
    /// True once a `ps` snapshot has completed successfully at least once, so
    /// the view can tell "still loading for the first time" apart from
    /// "search matched nothing" - both look like an empty `entries` array
    /// otherwise.
    @Published private(set) var hasLoadedOnce = false

    private let cacheLock = NSLock()
    private var lastRefresh: TimeInterval = 0
    private let cacheFreshSeconds: TimeInterval = 3

    private var restartObserver: NSObjectProtocol?
    private var pendingRestartPID: pid_t?
    private var pendingRestartURL: URL?

    private init() {
        sortBy = SortBy(rawValue: UserDefaults.standard.string(forKey: DefaultsKey.killProcessSortBy) ?? "cpu") ?? .cpu
        sortAscending = UserDefaults.standard.bool(forKey: DefaultsKey.killProcessSortAscending)
        groupRelated = UserDefaults.standard.bool(forKey: DefaultsKey.killProcessGroupRelated)
    }

    var sortedEntries: [KillProcessEntry] {
        let ascending = sortAscending
        return entries.sorted { lhs, rhs in
            switch sortBy {
            case .cpu:
                return KillProcessSupport.numberComesBefore(lhs.cpuPercent, rhs.cpuPercent,
                                                            lhsPID: lhs.pid, rhsPID: rhs.pid,
                                                            ascending: ascending)
            case .memory:
                return KillProcessSupport.numberComesBefore(lhs.memoryBytes, rhs.memoryBytes,
                                                            lhsPID: lhs.pid, rhsPID: rhs.pid,
                                                            ascending: ascending)
            case .name:
                return KillProcessSupport.nameComesBefore(lhs.name, rhs.name,
                                                          lhsPID: lhs.pid, rhsPID: rhs.pid,
                                                          ascending: ascending)
            case .pid:
                return KillProcessSupport.numberComesBefore(Double(lhs.pid), Double(rhs.pid),
                                                            lhsPID: lhs.pid, rhsPID: rhs.pid,
                                                            ascending: ascending)
            }
        }
    }

    var filteredEntries: [KillProcessEntry] {
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { return sortedEntries }
        return sortedEntries.filter {
            $0.name.lowercased().contains(needle) || String($0.pid) == needle
        }
    }

    /// Column-header sorting: clicking the active column flips direction,
    /// clicking a different one switches to it at that column's natural
    /// default direction (highest-first for CPU/memory/PID, A-Z for name).
    func toggleSort(_ value: SortBy) {
        if sortBy == value {
            sortAscending.toggle()
        } else {
            sortBy = value
            sortAscending = value == .name
        }
        UserDefaults.standard.set(sortBy.rawValue, forKey: DefaultsKey.killProcessSortBy)
        UserDefaults.standard.set(sortAscending, forKey: DefaultsKey.killProcessSortAscending)
    }

    func setGroupRelated(_ value: Bool) {
        groupRelated = value
        UserDefaults.standard.set(value, forKey: DefaultsKey.killProcessGroupRelated)
        refresh(force: true)
    }

    /// Refreshes the process list off the main thread and republishes on the
    /// main thread. `force` bypasses the freshness cache, so a kill's
    /// reconciling refresh and an explicit tap of the refresh button always
    /// see the current state. `completion` always fires on the main thread,
    /// even when the cache was already fresh, so a caller that needs the
    /// current snapshot (the Command Bar's lazy load) can sequence off it
    /// instead of guessing at a delay.
    func refresh(force: Bool = false, completion: (() -> Void)? = nil) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.refresh(force: force, completion: completion) }
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        cacheLock.lock()
        let fresh = !force && now - lastRefresh < cacheFreshSeconds
        cacheLock.unlock()
        guard !fresh else {
            completion?()
            return
        }

        isRefreshing = true
        let grouped = groupRelated
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let rows = Self.snapshot(grouped: grouped)
            DispatchQueue.main.async {
                guard let self else {
                    completion?()
                    return
                }
                // A failed or empty `ps` call (transient - a timeout under
                // load, a hiccup) must never wipe a list that was already
                // showing good data; only a genuine snapshot replaces it.
                if let rows {
                    self.entries = rows
                    self.hasLoadedOnce = true
                }
                self.isRefreshing = false
                self.cacheLock.lock()
                self.lastRefresh = ProcessInfo.processInfo.systemUptime
                self.cacheLock.unlock()
                completion?()
            }
        }
    }

    // MARK: - Kill

    func kill(_ entry: KillProcessEntry, force: Bool, onRefusal: (() -> Void)? = nil) {
        guard !entry.isProtected, let target = Self.target(for: entry) else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = self.killBatch([target], force: force, adminPromptProcessName: entry.name)
            self.finishKill(outcome, onRefusal: onRefusal)
        }
    }

    /// Kills a process identified by its pid, name, and kernel start time.
    /// This is the shared safe path for rows supplied by another feature.
    func kill(pid: pid_t,
              name: String,
              startedAt: UInt64,
              force: Bool,
              completion: (() -> Void)? = nil) {
        guard !Self.isProtected(pid: pid, name: name) else {
            completion?()
            return
        }
        let target = KillTarget(pid: pid, startedAt: startedAt)
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = self.killBatch([target], force: force, adminPromptProcessName: name)
            self.finishKill(outcome, completion: completion)
        }
    }

    /// Kills every currently listed process sharing this exact name.
    func killAll(named name: String, force: Bool, onRefusal: (() -> Void)? = nil) {
        let targets = entries.filter { $0.name == name && !$0.isProtected }
            .compactMap(Self.target(for:))
        guard !targets.isEmpty else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = self.killBatch(targets, force: force, adminPromptProcessName: name)
            self.finishKill(outcome, onRefusal: onRefusal)
        }
    }

    /// Kills a process together with every descendant, deepest first, so a
    /// parent never outlives children it might otherwise try to restart.
    func killTree(_ entry: KillProcessEntry, force: Bool, onRefusal: (() -> Void)? = nil) {
        guard !entry.isProtected, let root = Self.target(for: entry) else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            guard Self.identityMatches(root) else { return }
            let descendants = Self.descendants(of: entry.pid)
                .filter { !Self.isProtected(pid: $0) }
                .compactMap(Self.currentTarget(pid:))
            let targets = Array(descendants.reversed()) + [root]
            let outcome = self.killBatch(targets, force: force, adminPromptProcessName: entry.name)
            self.finishKill(outcome, onRefusal: onRefusal)
        }
    }

    /// Sends the direct-kill signal to every pid, then escalates every pid
    /// that came back EPERM through a single `AdminShell` prompt, so killing
    /// several processes owned by another user asks for the password once.
    private func killBatch(_ targets: [KillTarget],
                           force: Bool,
                           adminPromptProcessName: String) -> KillOutcome {
        var outcome = KillOutcome()
        var needsAdmin: [AdminKillTarget] = []
        for target in targets {
            guard !Self.isProtected(pid: target.pid), Self.identityMatches(target) else { continue }
            switch Self.attemptDirectKill(target: target, force: force) {
            case .killed, .alreadyGone:
                outcome.removed.insert(target.pid)
            case .needsAdmin:
                if let description = Self.currentStartDescription(pid: target.pid),
                   Self.identityMatches(target) {
                    needsAdmin.append(AdminKillTarget(target: target,
                                                      startDescription: description))
                }
            case .failed:
                outcome.refused.append(target)
            case .stale:
                break
            }
        }
        guard !needsAdmin.isEmpty else { return outcome }

        let signalFlag = force ? "-9" : "-15"
        let command = needsAdmin.map { candidate in
            let pid = candidate.target.pid
            return "if [ \"$(LC_ALL=C /bin/ps -p \(pid) -o lstart= | /usr/bin/xargs)\" = '\(candidate.startDescription)' ]; then /bin/kill \(signalFlag) \(pid); fi"
        }.joined(separator: "; ")
        let prompt = String(format: FeatureStrings.killProcess(L10n.shared.language).adminPromptFormat,
                            adminPromptProcessName)
        if AdminShell.runSync(command, prompt: prompt) {
            for candidate in needsAdmin {
                if !Self.identityMatches(candidate.target) {
                    outcome.removed.insert(candidate.target.pid)
                } else if force {
                    outcome.refused.append(candidate.target)
                }
            }
        }
        return outcome
    }

    private static func attemptDirectKill(target: KillTarget, force: Bool) -> DirectKillResult {
        guard identityMatches(target) else { return .stale }
        let pid = target.pid
        if let running = NSRunningApplication(processIdentifier: pid),
           !running.isTerminated, running.activationPolicy == .regular {
            guard identityMatches(target) else { return .stale }
            return (force ? running.forceTerminate() : running.terminate()) ? .killed : .failed
        }
        let signal = force ? SIGKILL : SIGTERM
        guard identityMatches(target) else { return .stale }
        if Darwin.kill(pid, signal) == 0 { return .killed }
        switch errno {
        case EPERM: return .needsAdmin
        case ESRCH: return .alreadyGone
        default: return .failed
        }
    }

    /// Removes killed rows immediately so the list feels responsive, then
    /// reconciles with a real `ps` snapshot shortly after - long enough for
    /// the kernel to have reaped the process, short enough nobody notices
    /// the wait.
    private func finishKill(_ outcome: KillOutcome,
                            onRefusal: (() -> Void)? = nil,
                            completion: (() -> Void)? = nil) {
        DispatchQueue.main.async {
            if !outcome.removed.isEmpty {
                self.entries.removeAll { outcome.removed.contains($0.pid) }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.refresh(force: true)
            completion?()
            // A process on its way out counts as gone, so it is asked for again.
            if outcome.refused.contains(where: Self.identityMatches) { onRefusal?() }
        }
    }

    /// Every descendant of `pid`, walked in memory from a single `ps` parent
    /// table. The BFS used to run `pgrep -P` once per pid it had found, so
    /// tearing down a tree of a few hundred processes forked that many short
    /// lived helpers one after another - seconds of stalling while the list
    /// had already dropped the rows.
    ///
    /// A grandchild forked between this snapshot and the signal is missed;
    /// the per-pid `pgrep` walk raced the same way, and `killBatch` still
    /// re-checks every target's identity before it signals anything.
    private static func descendants(of pid: pid_t) -> [pid_t] {
        let listing = Shell.run("/bin/ps", ["-eo", "pid,ppid"])
        guard listing.status == 0 else { return [] }
        let parents: [(pid: pid_t, ppid: pid_t)] = listing.output
            .split(separator: "\n").dropFirst().compactMap { line in
                let columns = line.split(separator: " ", omittingEmptySubsequences: true)
                guard columns.count >= 2, let child = pid_t(columns[0]),
                      let parent = pid_t(columns[1]) else { return nil }
                return (child, parent)
            }
        return KillProcessSupport.descendants(of: pid, parents: parents)
    }

    // MARK: - Restart

    func canRestart(_ entry: KillProcessEntry) -> Bool {
        !entry.isProtected && entry.bundleURL != nil && entry.startedAt != nil
    }

    /// Terminates the app, waits for the real termination notification (not
    /// a fixed delay), then relaunches it - the same sequence
    /// `CommandBarService.restart` uses for its own restart row.
    func restart(_ entry: KillProcessEntry) {
        guard !entry.isProtected,
              let url = entry.bundleURL,
              let target = Self.target(for: entry) else { return }
        cancelPendingRestart()
        pendingRestartPID = entry.pid
        pendingRestartURL = url
        restartObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] note in
            guard let terminated = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  terminated.processIdentifier == self?.pendingRestartPID else { return }
            self?.completeRestart()
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Self.attemptDirectKill(target: target, force: false)
            switch result {
            case .failed, .needsAdmin, .stale:
                DispatchQueue.main.async { self?.cancelPendingRestart() }
            case .killed, .alreadyGone:
                break
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard self?.pendingRestartPID == entry.pid else { return }
            self?.cancelPendingRestart()
        }
    }

    private func completeRestart() {
        guard let url = pendingRestartURL else {
            cancelPendingRestart()
            return
        }
        cancelPendingRestart()
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, _ in
            self?.refresh(force: true)
        }
    }

    private func cancelPendingRestart() {
        if let restartObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(restartObserver)
        }
        restartObserver = nil
        pendingRestartPID = nil
        pendingRestartURL = nil
    }

    // MARK: - Protected Processes

    static func isProtected(pid: pid_t, name: String = "", path: String = "") -> Bool {
        KillProcessSupport.isProtected(pid: pid, name: name, path: path)
    }

    static func startTime(for pid: pid_t) -> UInt64? {
        currentStartTime(pid: pid)
    }

    private static func target(for entry: KillProcessEntry) -> KillTarget? {
        guard let startedAt = entry.startedAt else { return nil }
        return KillTarget(pid: entry.pid, startedAt: startedAt)
    }

    private static func currentTarget(pid: pid_t) -> KillTarget? {
        currentStartTime(pid: pid).map { KillTarget(pid: pid, startedAt: $0) }
    }

    private static func identityMatches(_ target: KillTarget) -> Bool {
        currentStartTime(pid: target.pid) == target.startedAt
    }

    private static func currentStartTime(pid: pid_t,
                                         expectedParent: pid_t? = nil,
                                         expectedPath: String? = nil) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        if let expectedParent, pid_t(info.pbi_ppid) != expectedParent { return nil }
        if let expectedPath, expectedPath.contains("/") {
            var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
            guard proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count)) > 0,
                  String(cString: pathBuffer) == expectedPath else { return nil }
        }
        return info.pbi_start_tvsec &* 1_000_000 &+ info.pbi_start_tvusec
    }

    private static func currentStartDescription(pid: pid_t) -> String? {
        let result = Shell.run("/usr/bin/env", ["LC_ALL=C", "/bin/ps", "-p", String(pid),
                                                "-o", "lstart="])
        guard result.status == 0 else { return nil }
        return KillProcessSupport.normalizedStartDescription(result.output)
    }

    // MARK: - Snapshot

    /// Nil on a failed or clearly-wrong snapshot (a timed-out or non-zero
    /// `ps`, or zero rows parsed - never legitimately true on a running Mac),
    /// so a transient hiccup can be told apart from an actually-empty list.
    private static func snapshot(grouped: Bool) -> [KillProcessEntry]? {
        let result = Shell.run("/bin/ps", ProcessTable.psArguments)
        guard result.status == 0 else { return nil }
        let rows = entries(from: ProcessTable.parse(result.output))
        guard !rows.isEmpty else { return nil }
        return (grouped ? groupedByApp(rows) : rows).sorted { $0.cpuPercent > $1.cpuPercent }
    }

    /// Enriches the shared `ps` rows with what only this list needs: the
    /// running app, the kernel start time and the responsible app's name.
    /// Too costly for the once-a-second rankings, so it stays here.
    private static func entries(from table: [PSProcessRow]) -> [KillProcessEntry] {
        var rows: [KillProcessEntry] = []
        for row in table {
            let pid = row.pid
            let ppid = row.ppid
            let cpu = row.cpuPercent
            let commandPath = row.commandPath
            let shortName = row.shortName
            let running = NSRunningApplication(processIdentifier: pid)
            let startedAt = currentStartTime(pid: pid,
                                             expectedParent: ppid,
                                             expectedPath: commandPath)
            let isProt = isProtected(pid: pid, name: shortName, path: commandPath)
                || startedAt == nil
            rows.append(KillProcessEntry(
                pid: pid,
                ppid: ppid,
                name: ResponsibleProcess.displayName(pid: pid, fallback: shortName),
                path: commandPath,
                cpuPercent: cpu,
                memoryBytes: row.rssBytes,
                isRegularApp: running?.activationPolicy == .regular,
                bundleURL: running?.bundleURL,
                groupedCount: 1,
                isProtected: isProt,
                startedAt: startedAt))
        }
        return rows
    }

    /// Folds helper processes under the app responsible for them, summing
    /// their CPU/memory - the same grouping `ProcessUsageService` applies to
    /// the resource breakdown, reused here via `ResponsibleProcess`.
    private static func groupedByApp(_ rows: [KillProcessEntry]) -> [KillProcessEntry] {
        var byOwner: [pid_t: [KillProcessEntry]] = [:]
        for row in rows {
            byOwner[ResponsibleProcess.owner(of: row.pid), default: []].append(row)
        }
        return byOwner.compactMap { owner, members in
            guard let primary = members.first(where: { $0.pid == owner }) else { return nil }
            let running = NSRunningApplication(processIdentifier: owner)
            let isProt = isProtected(pid: owner, name: primary.name, path: primary.path)
                || primary.startedAt == nil
            return KillProcessEntry(
                pid: owner,
                ppid: primary.ppid,
                name: ResponsibleProcess.displayName(pid: owner, fallback: primary.name),
                path: primary.path,
                cpuPercent: members.reduce(0) { $0 + $1.cpuPercent },
                memoryBytes: members.reduce(0) { $0 + $1.memoryBytes },
                isRegularApp: running?.activationPolicy == .regular,
                bundleURL: running?.bundleURL,
                groupedCount: members.count,
                isProtected: isProt,
                startedAt: primary.startedAt)
        }
    }
}
