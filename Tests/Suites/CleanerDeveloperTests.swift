// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// Which developer folders a cleaning may take without anybody looking. The
/// home folder here is a temporary one, and nothing is moved.
enum CleanerDeveloperTests {
    static func run(_ suite: TestSuite) {
        let manager = FileManager.default
        // The real path, as the home folder has: links are never cleaned.
        let home = manager.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("cleaner-developer-\(UUID().uuidString)", isDirectory: true)
        defer { try? manager.removeItem(at: home) }
        let checked = CleanerPolicy.developerJunkPaths
        let unchecked = CleanerPolicy.developerJunkPathsUnchecked
        do {
            for path in checked + unchecked {
                let folder = URL(fileURLWithPath: home.path + path)
                try manager.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data(repeating: 1, count: 20_000).write(to: folder.appendingPathComponent("file"))
            }
        } catch {
            suite.expect(false, "the folders of the test are made: \(error)")
            return
        }

        func scan(xcode: Bool) -> [String: JunkCleaner.Item] {
            let found = JunkCleaner.scanDeveloperJunk(home: home.path, xcodeRunning: xcode)
            return Dictionary(uniqueKeysWithValues: found.map { (String($0.url.path.dropFirst(home.path.count)), $0) })
        }
        let quiet = scan(xcode: false)
        suite.expect(Set(quiet.keys) == Set(checked + unchecked), "every folder is offered once (\(quiet.count))")
        for system in ["iOS", "watchOS", "tvOS"] {
            let item = quiet["/Library/Developer/Xcode/\(system) DeviceSupport"]
            suite.expect(item != nil && item?.include == false && item?.recommended == false,
                         "the \(system) device support is found and left for the person to decide")
        }
        // An unattended pass takes what starts checked, and nothing else.
        suite.expect(Set(quiet.values.filter(\.include).map(\.url.path)) == Set(checked.map { home.path + $0 }),
                     "only what the next build makes again starts checked")

        let building = scan(xcode: true)
        let derived = CleanerPolicy.derivedDataPath
        suite.expect(Set(building.values.filter(\.include).map(\.url.path))
                     == Set(checked.filter { $0 != derived }.map { home.path + $0 }),
                     "with Xcode open its build products are not checked either")

        func mayRemove(_ item: JunkCleaner.Item?, xcode: Bool) -> Bool? {
            item.map {
                JunkCleaner.mayRemove($0, installedApps: { [] }, audioPluginIDs: [], home: home.path,
                                      xcodeRunning: { xcode })
            }
        }
        suite.expect(mayRemove(quiet[derived], xcode: false) == true, "build products go when nobody builds")
        suite.expect(mayRemove(quiet[derived], xcode: true) == false, "they stay if Xcode was opened after the scan")
        suite.expect(mayRemove(building[derived], xcode: true) == true, "unless the person checked them with it open")
        suite.expect(mayRemove(quiet["/Library/Developer/CoreSimulator/Caches"], xcode: true) == true,
                     "and Xcode keeps nothing else")
    }
}
