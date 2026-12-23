// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Carbon.HIToolbox
import Foundation

/// What opening the Command Bar costs, and what a key held through it may do.
/// The app folders are read again only after something in them changed, and a
/// change always shows at once.
enum CommandBarOpeningTests {
    static func run(_ suite: TestSuite) {
        keptWalk(suite)
        spotlightAnswers(suite)
        latinTitles(suite)
        heldReturn(suite)
        systemTools(suite)
    }

    private static func keptWalk(_ suite: TestSuite) {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("ryzenstatus-walks-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        /// Everything in the fixture was last changed long ago, except what
        /// `settle` is not told to touch.
        var clock = Date(timeIntervalSinceNow: -100_000)
        func settle(_ urls: [URL]) {
            clock.addTimeInterval(10)
            for url in urls { try? fm.setAttributes([.modificationDate: clock], ofItemAtPath: url.path) }
        }
        func makeApp(_ name: String, id: String, in folder: URL) -> URL {
            let app = folder.appendingPathComponent(name + ".app", isDirectory: true)
            let contents = app.appendingPathComponent("Contents", isDirectory: true)
            try? fm.createDirectory(at: contents, withIntermediateDirectories: true)
            writeInfo(id, in: app)
            settle([contents.appendingPathComponent("Info.plist"), contents, app, folder])
            return app
        }
        func writeInfo(_ id: String, in app: URL) {
            let info: [String: Any] = ["CFBundleIdentifier": id, "CFBundlePackageType": "APPL"]
            let data = try? PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try? data?.write(to: app.appendingPathComponent("Contents/Info.plist"))
        }

        let vendor = root.appendingPathComponent("Vendor", isDirectory: true)
        try? fm.createDirectory(at: vendor, withIntermediateDirectories: true)
        let first = makeApp("First", id: "com.example.first", in: vendor)
        settle([root])
        let absent = root.appendingPathComponent("Absent", isDirectory: true)

        let walks = ApplicationWalks()
        let request = ApplicationWalks.Request(roots: [root.path], includeSystemApplications: false,
                                               includeBundledApplications: true)
        /// Whether a walk is still kept, without making one.
        func kept() -> Bool {
            var read = false
            _ = walks.walk(for: request) { stamps in
                read = true
                stamps = nil
                return .init(apps: [], seen: [])
            }
            return !read
        }
        func list() -> [String] {
            InstalledApps.installedApplications(includeBundledApplications: true, roots: [root], walks: walks)
                .map(\.name)
        }

        suite.expect(list() == ["First"] && kept(), "a walk is kept while nothing changes")
        suite.expect(list() == ["First"], "and answers the next opening")
        suite.expect(InstalledApps.installedApplications(includeBundledApplications: true, roots: [root]).map(\.name)
                        == ["First"], "a caller that keeps nothing reads the folders")

        let second = makeApp("Second", id: "com.example.second", in: vendor)
        suite.expect(list() == ["First", "Second"], "an app that lands in a folder below shows at once")
        suite.expect(kept(), "and the new walk is kept in turn")

        let third = makeApp("Third", id: "com.example.third", in: root)
        suite.expect(list() == ["First", "Second", "Third"], "so does one beside the others")

        try? fm.removeItem(at: second)
        settle([vendor])
        suite.expect(list() == ["First", "Third"], "a removed app goes at once")

        let tools = first.appendingPathComponent("Contents/Applications", isDirectory: true)
        try? fm.createDirectory(at: tools, withIntermediateDirectories: true)
        settle([first.appendingPathComponent("Contents")])
        _ = list()
        _ = makeApp("Tool", id: "com.example.tool", in: tools)
        suite.expect(list() == ["First", "Third", "Tool"], "a tool added inside an app shows at once")

        suite.expect(kept(), "and the walk after it is kept")
        writeInfo("com.example.renamed", in: third)
        settle([third.appendingPathComponent("Contents/Info.plist")])
        suite.expect(!kept(), "an app updated in place is read again")
        walks.forget()

        try? Data().write(to: vendor.appendingPathComponent("now"))
        _ = list()
        suite.expect(!kept(), "a walk made while a folder is being written is not kept")

        // A folder that did not exist when the walk was made.
        settle([vendor])
        func listBoth() -> [String] {
            InstalledApps.installedApplications(roots: [root, absent], walks: walks).map(\.name)
        }
        suite.expect(listBoth() == ["First", "Third"], "a missing folder adds nothing")
        _ = makeApp("Late", id: "com.example.late", in: absent)
        settle([root])
        suite.expect(listBoth().contains("Late"), "and is read the day it appears")

        _ = list()
        walks.forget()
        suite.expect(!kept(), "turning the bar off lets the walk go")

        // `kept` leaves an empty walk behind.
        walks.forget()
        var made = false
        _ = walks.walk(for: request) { _ in
            made = true
            walks.forget()
            return .init(apps: [], seen: [])
        }
        suite.expect(made && !kept(), "even one that was being made at that moment")
    }

    private static func spotlightAnswers(_ suite: TestSuite) {
        let paths = CommandBarSpotlightPaths()
        var asked = 0
        func ask(_ answer: [String]?, at now: TimeInterval, maximumAge: TimeInterval) -> [String] {
            paths.paths(now: now, maximumAge: maximumAge) { asked += 1; return answer }
        }
        suite.expect(ask(nil, at: 100, maximumAge: 60).isEmpty && asked == 1, "a failed question has no answer")
        suite.expect(ask(["/a.app"], at: 101, maximumAge: 60) == ["/a.app"] && asked == 2, "and is asked again")
        suite.expect(ask(["/b.app"], at: 160, maximumAge: 60) == ["/a.app"] && asked == 2,
                     "a second opening within the minute starts no process")
        suite.expect(ask(["/b.app"], at: 161, maximumAge: 60) == ["/b.app"] && asked == 3, "after it, a new one")
        suite.expect(ask(["/c.app"], at: 162, maximumAge: 0) == ["/c.app"] && asked == 4,
                     "the uninstaller always asks")
        suite.expect(ask(["/d.app"], at: 163, maximumAge: 60) == ["/c.app"] && asked == 4,
                     "and its answer serves the bar")
    }

    private static func latinTitles(_ suite: TestSuite) {
        suite.expect(CommandBarSearch.pinyinKeywords("System Information").isEmpty
                        && CommandBarSearch.pinyinKeywords("Télécommande №5 Привет").isEmpty,
                     "a title with nothing to romanize adds no keywords")
        suite.expect(CommandBarSearch.pinyinKeywords("微信") == "weixin wx", "a Han title keeps its spellings")
        suite.expect(!CommandBarSearch.pinyinKeywords("\u{2E97}").isEmpty, "a lone radical too")

        // The shortcut may only skip what the transform leaves alone.
        var changed: [String] = []
        for value in UInt32(0x20)..<0x2E80 {
            guard let scalar = Unicode.Scalar(value) else { continue }
            let text = NSMutableString(string: String(Character(scalar)))
            let before = text as String
            CFStringTransform(text, nil, kCFStringTransformMandarinLatin, false)
            if text as String != before { changed.append(String(value, radix: 16)) }
        }
        suite.expect(changed.isEmpty, "nothing below the Han blocks is romanized: \(changed.prefix(5))")
    }

    /// Holding Return on Restart opened the question and answered it.
    private static func heldReturn(_ suite: TestSuite) {
        typealias Mode = CommandBarService.Mode
        let returns = [kVK_Return, kVK_ANSI_KeypadEnter]
        for mode in [Mode.confirm(entryID: "action.power.restart"), .confirm(entryID: "action.power.shutDown"),
                     .confirm(entryID: "action.emptyTrash"), .uninstallReview(entryID: "app"),
                     .uninstallHomebrewConfirm(entryID: "app")] {
            suite.expect(returns.allSatisfy { mode.ignoresRepeatedReturn($0, isRepeat: true) },
                         "\(mode) is not answered by a key still held")
            suite.expect(!returns.contains { mode.ignoresRepeatedReturn($0, isRepeat: false) },
                         "\(mode) is answered by a new press")
            suite.expect(![kVK_Escape, kVK_UpArrow, kVK_DownArrow, kVK_Tab].contains {
                mode.ignoresRepeatedReturn($0, isRepeat: true)
            }, "\(mode) leaves the other keys alone")
        }
        for mode in [Mode.search, .argument(entryID: "volume"), .actions(entryID: "app"),
                     .naming(entryID: "app"), .capturingShortcut(entryID: "app")] {
            suite.expect(!returns.contains { mode.ignoresRepeatedReturn($0, isRepeat: true) },
                         "\(mode) asks nothing, so Return works as before")
        }
    }

    /// Keychain Access and its neighbours live in a folder of CoreServices.
    private static func systemTools(_ suite: TestSuite) {
        let own = InstalledApps.applicationRoots(includeSystemApplications: false, homeDirectory: "/Users/tester")
        let all = InstalledApps.applicationRoots(includeSystemApplications: true, homeDirectory: "/Users/tester")
        let folder = URL(fileURLWithPath: "/System/Library/CoreServices/Applications", isDirectory: true)
        suite.expect(own.map(\.path) == ["/Applications", "/Users/tester/Applications"],
                     "a list of the person's apps reads only their two folders")
        suite.expect(all.map(\.path) == own.map(\.path) + ["/System/Applications", folder.path],
                     "one with the system's adds its two")

        let keychain = folder.appendingPathComponent("Keychain Access.app", isDirectory: true)
        guard FileManager.default.fileExists(atPath: keychain.path) else { return }
        let tools = InstalledApps.installedApplications(includeSystemApplications: true, roots: [folder])
            .filter { $0.url.path == keychain.path }
        suite.expect(tools.count == 1 && tools[0].isSystem && tools[0].bundleID == "com.apple.keychainaccess",
                     "Keychain Access is found once, as an app of the system")
        suite.expect(UninstallerSupport.acceptedApplicationIDs(tools).isEmpty, "and is never offered for removal")
        suite.expect(InstalledApps.installedApplications(roots: [folder]).isEmpty,
                     "a list without the system's apps leaves it out")
    }
}
