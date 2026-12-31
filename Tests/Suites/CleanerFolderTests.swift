// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The folders of macOS that a cleaning or an uninstall must leave standing:
/// the system cannot make some of them again, and without the one of the crash
/// reports every later report is lost. The home folder and the Trash are
/// temporary ones, and nobody asks Finder for anything.
enum CleanerFolderTests {
    private final class Mac {
        let home: URL
        let trash: URL
        /// What a real Trash would refuse, by name.
        var refused = Set<String>()
        /// What Finder was asked for, and whether it does it.
        var asked: [URL] = []
        var finderWorks = true
        /// Runs before each move, as anything else that happens on a Mac.
        var beforeMove: (URL) -> Void = { _ in }

        init() throws {
            // The real path, as a home folder has: links are never cleaned.
            let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent("cleaner-folders-\(UUID().uuidString)", isDirectory: true)
            home = base.appendingPathComponent("home", isDirectory: true)
            trash = base.appendingPathComponent("trash", isDirectory: true)
            for folder in [home.appendingPathComponent("Library"), trash] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
        }

        deinit { try? FileManager.default.removeItem(at: home.deletingLastPathComponent()) }

        func url(_ path: String) -> URL { home.appendingPathComponent("Library/" + path) }
        func exists(_ path: String) -> Bool { !UninstallerSupport.isConfirmedAbsent(at: url(path)) }

        func put(_ path: String) throws {
            try FileManager.default.createDirectory(at: url(path).deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try Data(repeating: 1, count: 20_000).write(to: url(path))
        }

        func mode(_ path: String) -> Int? {
            (try? FileManager.default.attributesOfItem(atPath: url(path).path))?[.posixPermissions] as? Int
        }

        func identity(_ path: String) -> UninstallerSupport.FileIdentity? {
            UninstallerSupport.fileIdentity(at: url(path))
        }

        var trashed: Set<String> {
            Set((try? FileManager.default.contentsOfDirectory(atPath: trash.path)) ?? [])
        }

        private func move(_ url: URL) throws {
            var place = trash.appendingPathComponent(url.lastPathComponent)
            // As the Trash does with a second one of the same name.
            if !UninstallerSupport.isConfirmedAbsent(at: place) {
                place = trash.appendingPathComponent(url.lastPathComponent + " " + UUID().uuidString)
            }
            try FileManager.default.moveItem(at: url, to: place)
        }

        var tools: JunkCleaner.Tools {
            JunkCleaner.Tools(
                home: home.path,
                check: { [home] _ in {
                    JunkCleaner.mayRemove($0, installedApps: { [] }, audioPluginIDs: [], home: home.path,
                                          xcodeRunning: { false })
                } },
                trash: { [self] in
                    beforeMove($0)
                    if refused.contains($0.lastPathComponent) { throw CocoaError(.fileWriteNoPermission) }
                    try move($0)
                },
                emptyTrash: { false },
                mayAskFinder: { true },
                askFinder: { [self] in
                    asked += $0
                    if finderWorks { $0.forEach { try? move($0) } }
                })
        }

        func item(_ path: String, _ category: CleanerSupport.Category = .logs) -> JunkCleaner.Item {
            JunkCleaner.Item(url: url(path), category: category, size: 40_000, detail: path, recommended: true)
        }
    }

    static func run(_ suite: TestSuite) {
        do {
            try crashReports(suite)
            try refusals(suite)
            try restoring(suite)
            try otherFolders(suite)
            try uninstaller(suite)
        } catch {
            suite.expect(false, "the folders of the test are made: \(error)")
        }
    }

    private static let reports = "Logs/DiagnosticReports"

    private static func crashReports(_ suite: TestSuite) throws {
        let mac = try Mac()
        try mac.put(reports + "/App-1.ips")
        try mac.put(reports + "/Folder/inside.txt")
        try mac.put(reports + "/.hidden")
        try mac.put(reports + "/Retired/App-0.ips")
        try mac.put(reports + "/.DS_Store")
        try FileManager.default.setAttributes([.posixPermissions: 0o770], ofItemAtPath: mac.url(reports).path)
        let before = mac.identity(reports)

        let rows = JunkCleaner.scanLogs(excluding: [], home: mac.home.path)
        suite.expect(rows.map(\.url.path) == [mac.url(reports).path], "the crash reports are one row (\(rows.count))")
        guard let row = rows.first else { return }
        let outcome = JunkCleaner.remove([row], escalate: false, with: mac.tools)
        suite.expect(outcome.freed == row.size && outcome.failed.isEmpty && row.size > 0,
                     "all that the row offered was cleaned (\(outcome))")
        suite.expect(mac.trashed == ["App-1.ips", "Folder", ".hidden", "App-0.ips"],
                     "what is inside goes to the Trash (\(mac.trashed.sorted()))")
        suite.expect(before != nil && mac.identity(reports) == before && mac.mode(reports) == 0o770,
                     "the folder is the same one, with its permissions")
        suite.expect(mac.exists(reports + "/Retired"), "so is the one of the retired reports")
        suite.expect(JunkCleaner.scanLogs(excluding: [], home: mac.home.path).isEmpty,
                     "an emptied folder is not offered again")
        suite.expect(mac.asked.isEmpty, "and Finder was not needed")
    }

    private static func refusals(_ suite: TestSuite) throws {
        // Nobody there to answer Finder: what the Trash refused stays.
        let alone = try Mac()
        try alone.put(reports + "/a.ips")
        try alone.put(reports + "/b.ips")
        alone.refused = ["b.ips"]
        let row = alone.item(reports)
        let left = Int64((try? alone.url(reports + "/b.ips")
            .resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
        let outcome = JunkCleaner.remove([row], escalate: false, with: alone.tools)
        suite.expect(left > 0 && outcome.failed == [row] && outcome.freed == row.size - left,
                     "a report that stays is told, and only the rest counts as freed (\(outcome))")
        suite.expect(alone.asked.isEmpty && alone.exists(reports + "/b.ips"), "and nobody is asked")

        // Every one that stays is told, whatever stopped it, in the order of the list.
        let several = try Mac()
        for name in ["one.log", "two.log", "three.log"] { try several.put(name) }
        several.refused = ["three.log"]
        let gone = several.item("two.log")
        let list = [several.item("three.log"), several.item("one.log"), gone, several.item("Bin", .trash)]
        try FileManager.default.removeItem(at: gone.url)
        let mixed = JunkCleaner.remove(list, escalate: false, with: several.tools)
        suite.expect(mixed.failed == [list[0], gone, list[3]] && mixed.freed == 40_000,
                     "a refused find, a changed one and the Trash are all named (\(mixed))")
        let page = SourceText.file("UI/Cleaner/CleanerView.swift").components(separatedBy: "func doneState(").last ?? ""
        suite.expect(page.contains("doneSymbol(hasLeftovers: failed > 0)") && page.contains("UninstallFailureNote(names:"),
                     "the last page shows no tick over what stayed, and says what it was")

        // Someone there: Finder gets the reports, never the folder nor a link.
        let mac = try Mac()
        try mac.put(reports + "/a.ips")
        try mac.put(reports + "/b.ips")
        try mac.put("Elsewhere/kept.txt")
        try FileManager.default.createSymbolicLink(at: mac.url(reports + "/link"),
                                                   withDestinationURL: mac.url("Elsewhere"))
        mac.refused = ["b.ips", "link"]
        let second = JunkCleaner.remove([mac.item(reports)], escalate: true, with: mac.tools)
        suite.expect(mac.asked.map(\.path) == [mac.url(reports + "/b.ips").path],
                     "Finder is asked for what is left inside (\(mac.asked.map(\.lastPathComponent)))")
        suite.expect(mac.exists(reports) && mac.exists("Elsewhere/kept.txt") && second.failed.count == 1,
                     "the folder stands, and a link does not lead anywhere else")

        // The service may take a report away while the others go.
        let busy = try Mac()
        try busy.put(reports + "/a.ips")
        try busy.put(reports + "/b.ips")
        busy.beforeMove = { try? FileManager.default.removeItem(at: $0) }
        let third = JunkCleaner.remove([busy.item(reports)], escalate: true, with: busy.tools)
        suite.expect(third.failed.isEmpty && third.freed == 40_000 && busy.asked.isEmpty,
                     "what is gone by itself is no failure, nor a question for Finder (\(third))")

        // A folder that cannot be read is told and left to nobody.
        let closed = try Mac()
        try closed.put(reports + "/a.ips")
        let closedRow = closed.item(reports)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: closed.url(reports).path)
        let fourth = JunkCleaner.remove([closedRow], escalate: true, with: closed.tools)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: closed.url(reports).path)
        suite.expect(fourth.failed == [closedRow] && fourth.freed == 0 && closed.asked.isEmpty && closed.exists(reports),
                     "one that cannot be read is not handed to Finder whole")
    }

    private static func restoring(_ suite: TestSuite) throws {
        let mac = try Mac()
        try mac.put("Caches/com.example.app/file")
        _ = JunkCleaner.remove([mac.item("Caches/com.example.app", .caches)], escalate: false, with: mac.tools)
        suite.expect(mac.exists(reports) && mac.mode(reports) == 0o700 && mac.mode("Logs") == 0o700,
                     "a cleaning makes the folder of the crash reports again, private to the person")

        // Whatever is there already is the person's or the system's.
        let kept = try Mac()
        try kept.put(reports + "/a.ips")
        try FileManager.default.setAttributes([.posixPermissions: 0o770], ofItemAtPath: kept.url(reports).path)
        StandingFolders.restoreCrashReports(home: kept.home.path)
        suite.expect(kept.mode(reports) == 0o770 && kept.exists(reports + "/a.ips"), "one that stands is not touched")

        let linked = try Mac()
        try linked.put("Logs/other")
        try FileManager.default.createSymbolicLink(at: linked.url(reports), withDestinationURL: linked.url("Nowhere"))
        StandingFolders.restoreCrashReports(home: linked.home.path)
        suite.expect(UninstallerSupport.isSymbolicLink(linked.url(reports)) && !linked.exists("Nowhere"),
                     "nor is a link of the person, even a broken one")

        // Whoever lost it to an earlier version may never clean again.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let launch = (try? String(contentsOf: root.appendingPathComponent("Sources/RyzenStatus/App/AppDelegate.swift"),
                                  encoding: .utf8)) ?? ""
        let background = launch.range(of: "DispatchQueue.global(qos: .utility).async {").map { launch[$0.upperBound...] } ?? ""
        let block = background.range(of: "\n        }\n").map { background[..<$0.lowerBound] } ?? ""
        suite.expect(block.contains("StandingFolders.restoreCrashReports()"),
                     "every launch looks for it once, away from the main thread")
    }

    private static func otherFolders(_ suite: TestSuite) throws {
        let mac = try Mac()
        // Services of macOS, and bare names that may be: emptied. Those of
        // apps and tools go whole, as nobody misses them.
        let stay = ["Caches/com.apple.example", "Caches/GeoServices", "Logs/com.apple.example", "Logs/Assistant"]
        let go = ["Caches/com.example.app", "Caches/Homebrew", "Logs/com.example.app"]
        for path in stay + go { try mac.put(path + "/file-" + path.replacingOccurrences(of: "/", with: "-")) }
        try mac.put("Logs/single.log")
        let scanned = JunkCleaner.scanCaches(excluding: [], audioPluginIDs: [], home: mac.home.path)
            + JunkCleaner.scanLogs(excluding: [], home: mac.home.path)
        suite.expect(Set(scanned.map(\.url.path)) == Set((stay + go + ["Logs/single.log"]).map { mac.url($0).path }),
                     "all of them are offered (\(scanned.count))")
        let outcome = JunkCleaner.remove(scanned, escalate: false, with: mac.tools)
        suite.expect(outcome.failed.isEmpty && outcome.freed == scanned.reduce(0) { $0 + $1.size },
                     "and all of them are cleaned (\(outcome))")
        for path in stay {
            suite.expect(mac.exists(path) && (try? FileManager.default.contentsOfDirectory(atPath: mac.url(path).path)) == [],
                         "\(path) stays, empty")
        }
        for path in go + ["Logs/single.log"] { suite.expect(!mac.exists(path), "\(path) goes whole") }

        // No fault of a scan may take one of the shared folders.
        for path in ["Logs", "Caches", "Fonts", "Logs/DiagnosticReports/Retired", "Application Support/CrashReporter",
                     "Saved Application State", "LaunchAgents"] {
            try mac.put(path + "/x")
            let refused = JunkCleaner.remove([mac.item(path)], escalate: true, with: mac.tools)
            suite.expect(refused.freed == 0 && refused.failed.map(\.url.path) == [mac.url(path).path]
                         && mac.exists(path + "/x") && mac.asked.isEmpty, "\(path) is never cleaned as such")
        }
        // The same names below the Library of the whole Mac.
        for path in ["/Library/Logs", "/Library/Caches", "/Library/Logs/DiagnosticReports",
                     "/Library/logs/diagnosticreports/Retired", "/Library"] {
            suite.expect(StandingFolders.contains(URL(fileURLWithPath: path), home: mac.home.path), "\(path) stands")
        }
        suite.expect(!StandingFolders.contains(URL(fileURLWithPath: "/Library/Caches/com.example.app"), home: mac.home.path)
                     && !StandingFolders.contains(URL(fileURLWithPath: "/tmp/Logs"), home: mac.home.path),
                     "and nothing else does")

        let simulator = "Developer/CoreSimulator/Caches"
        try mac.put(simulator + "/dyld/file")
        let developer = JunkCleaner.scanDeveloperJunk(home: mac.home.path, xcodeRunning: false)
        let done = JunkCleaner.remove(developer, escalate: false, with: mac.tools)
        suite.expect(developer.count == 1 && done.failed.isEmpty && mac.exists(simulator) && !mac.exists(simulator + "/dyld"),
                     "the caches of the simulators are emptied in place")
    }

    private static func uninstaller(_ suite: TestSuite) throws {
        let mac = try Mac()
        let library = mac.home.appendingPathComponent("Library", isDirectory: true)
        let shared = ["Logs", "Caches", "Fonts", "Sounds", "Audio", "Logs/DiagnosticReports", "Application Support",
                      "Application Support/CrashReporter", "Application Support/AddressBook"]
        let own = ["Caches/Example", "Logs/Example", "Example", "Application Support/Example/Logs"]
        for path in shared + own { try mac.put(path + "/x") }
        for path in shared {
            suite.expect(!UninstallerSupport.removalPathIsSafe(mac.url(path), within: library),
                         "an app named like \(path) does not take it")
        }
        for path in own {
            suite.expect(UninstallerSupport.removalPathIsSafe(mac.url(path), within: library), "\(path) still goes")
        }
        // Every folder where leftovers are looked for is shared by all apps.
        let searched = UninstallerSupport.searchFolders(home: mac.home, darwinCache: nil, darwinTemp: nil)
            .map(\.url).filter { $0.path.contains("/Library/") && !$0.path.hasPrefix("/Users/Shared") }
        let missing = searched.filter { !StandingFolders.contains($0, home: mac.home.path) }
        suite.expect(searched.count > 40 && missing.isEmpty,
                     "none of the \(searched.count) searched folders can be taken (\(missing.map(\.path)))")
    }
}
