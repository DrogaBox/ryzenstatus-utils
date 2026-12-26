// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// Which app a package updates, and which build is already installed. Nothing
/// here runs Homebrew or asks a server.
enum AppUpdatePackagesTests {
    private typealias Support = AppUpdatesSupport
    private typealias App = AppUpdatesSupport.InstalledApp

    static func run(_ suite: TestSuite) {
        packages(suite)
        excluded(suite)
        builds(suite)
        staleCheck(suite)
        catalog(suite)
    }

    private static func catalog(_ suite: TestSuite) {
        func parsed(_ entries: [String]) -> [String]? {
            Support.parseOnlineCatalog(Data("[\(entries.joined(separator: ","))]".utf8))?.map(\.token)
        }
        let good = (1...10).map {
            #"{"token":"app\#($0)","version":"1.0","artifacts":[{"app":["App\#($0).app"]}]}"#
        }
        let odd = #"{"token":"odd","version":"1.0","artifacts":[{"app":[{"source":"Odd.app"}]}]}"#
        let tokens = (1...10).map { "app\($0)" }
        suite.expect(parsed(good) == tokens, "every entry of a known shape is read")
        suite.expect(parsed(good + [odd]) == tokens, "one entry of an unknown shape is left out by itself")
        suite.expect(parsed(Array(good.prefix(3)) + [odd]) == nil,
                     "a list where many entries cannot be read is no catalog")
        suite.expect(parsed([]) == [] && Support.parseOnlineCatalog(Data("{}".utf8)) == nil,
                     "an empty list is empty and another document is no catalog")
    }

    private static let path = "/Applications/Karabiner-Elements.app"
    private static let identifier = "org.pqrs.Karabiner-Elements.Settings"

    private static func app(_ path: String = path, id: String = identifier, version: String = "16.3.0",
                            store: Bool = false) -> App {
        App(name: "Karabiner-Elements", bundleID: id, path: path, version: version, isFromAppStore: store)
    }

    private static func cask(_ token: String, name: String = "Karabiner Elements", names: [String] = [],
                             paths: [String] = []) -> HomebrewCaskRecord {
        HomebrewCaskRecord(token: token, displayName: name, installedVersion: "16.3.0", appFileNames: names,
                           appPaths: paths)
    }

    private static func update(_ token: String) -> HomebrewPackageUpdate {
        HomebrewPackageUpdate(kind: .cask, name: token, installedVersions: ["16.3.0"], currentVersion: "17.0.0",
                              isPinned: false)
    }

    /// The tokens of the packages that would be offered as updates.
    private static func offered(_ casks: [HomebrewCaskRecord], _ apps: [App]) -> [String] {
        Support.PackageInventory(installed: casks, apps: apps)
            .updates(outdated: casks.map { update($0.token) }).compactMap(\.token)
    }

    private static func packages(_ suite: TestSuite) {
        let installer = cask("karabiner-elements")
        let spaced = "/Applications/Karabiner Elements.app"
        suite.expect(offered([installer], [app()]) == ["karabiner-elements"],
                     "the installer's app is found with a hyphen in its name")
        suite.expect(offered([installer], [app(id: "com.example.other")]).isEmpty
                        && offered([installer], [app(store: true)]).isEmpty
                        && offered([installer], [app(version: "17.0.0")]).isEmpty,
                     "another app, a store copy or a current one is not offered")
        suite.expect(offered([cask("other-app", name: "Other App")],
                             [app("/Applications/Other-App.app", id: "com.example.other")]).isEmpty,
                     "a hyphen alone does not tie an app to a package")
        suite.expect(offered([installer], [app(), app(spaced, version: "")]).isEmpty,
                     "with two copies, one of them without a version, none is guessed")
        suite.expect(offered([installer], [app(version: " \n")]).isEmpty
                        && offered([installer], [app(id: "")]).isEmpty,
                     "an app that does not say its version or its identifier is not offered")
        let named = cask("named", names: ["Karabiner-Elements.app"])
        let exact = cask("exact", paths: [path])
        suite.expect(offered([installer, named], [app()]) == ["named"]
                        && offered([installer, named, exact], [app()]) == ["exact"],
                     "an exact path wins over a file name, and a file name over a guess")
        suite.expect(offered([exact, cask("second", paths: ["/Applications/./Karabiner-Elements.app"])], [app()]).isEmpty,
                     "two packages that name the same copy leave it alone")
    }

    private static func excluded(_ suite: TestSuite) {
        let installer = cask("karabiner-elements")
        var other = app("/Applications/Karabiner Elements.app", id: "com.example.other")
        other.isExcluded = true
        suite.expect(offered([installer], [app(), other]).isEmpty,
                     "an app left out by the person still counts when a package could be either")
        suite.expect(offered([cask("other", paths: [other.path])], [app(), other]).isEmpty
                        && Support.onlineCatalogCandidates(apps: [app(), other], coveredPaths: []) == [app()],
                     "and is never offered or looked up")
        let rule = Support.UpdateRule(bundleID: identifier, name: "Karabiner", version: nil)
        let skip = Support.UpdateRule(bundleID: "com.example.skip", name: "Skip", version: "2")
        suite.expect(Support.excludedBundleIDs(in: [rule, skip]) == [identifier],
                     "skipping one version does not leave the app out")
        let namesake = app("/Applications/Second.app", id: "com.example.second")
        let reported = Support.ReportedApps([app(), namesake])
        suite.expect(reported.visible(["Karabiner-Elements"], excluding: [identifier]) == ["Karabiner-Elements"]
                        && reported.visible(["Karabiner-Elements"], excluding: [identifier, namesake.bundleID]).isEmpty,
                     "a warning goes once every app of that name is left out")
    }

    private static func builds(_ suite: TestSuite) {
        for (version, build, release, newer) in [
            ("26.218.1108", "26218.1108.0006", "26.218.1108.0006", false),
            ("26.218.1108", "26218.1108.0006", "26.218.1108.0007", true),
            ("26.218.1108", "26218.1108.0010", "26.218.1108.0009", false),
            ("26.218.1108", "26218.1107.0006", "26.218.1108.0006", true),
            ("26.218.1108", "", "26.218.1108.0006", true),
            ("1.2.3", "12.3.4", "1.2.3.4", true),
            ("2.19.0", "2258", "2.19.0.2258", false),
            ("2.19.0", "2201", "2.19.0.2258", true),
        ] {
            let client = App(name: "Client", bundleID: "com.example.client", path: "/Applications/Client.app",
                             version: version, isFromAppStore: false, buildVersion: build)
            let installed = Support.installedNumber(client, against: release)
            suite.expect(Support.isNewer(release, than: installed) == newer,
                         "\(version) (\(build)) against \(release) is \(newer ? "an update" : "current")")
        }
        let client = App(name: "Client", bundleID: "com.example.client", path: "/Applications/Client.app",
                         version: "1.2", isFromAppStore: false, buildVersion: "123")
        suite.expect(Support.installedNumber(client, against: "1.2.123", allowCatalogHeuristics: false) == "1.2",
                     "a build that only looks like the release does not hide an update of the app's own feed")
    }

    /// A check already under way stops asking once the rules change.
    private static func staleCheck(_ suite: TestSuite) {
        let defaults = ScratchDefaults.make("app-updates-rules")
        let key = DefaultsKey.appUpdatesRules
        let before = defaults.string(forKey: key)
        let mayQuery = Support.CheckPreferences(defaults).requestGuard(in: defaults) { true }
        suite.expect(mayQuery(), "a check starts with the rules it read")
        defaults.set("changed", forKey: key)
        suite.expect(!mayQuery(), "and asks nothing more once they change")
        if let before { defaults.set(before, forKey: key) } else { defaults.removeObject(forKey: key) }
        suite.expect(!mayQuery(), "even if they change back")
    }
}
