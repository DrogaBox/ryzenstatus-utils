// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// Folders that belong to macOS and to no app. Many are made once, with the
/// account or with the system, and the service that writes inside may not be
/// allowed to make them again: without `Logs/DiagnosticReports` every crash
/// report of that person is lost from then on. What is inside may go; the
/// folder itself stays where it is, with its permissions.
enum StandingFolders {
    /// Relative to a Library folder, the person's or the one of the whole Mac.
    private static let paths = [
        "Accessibility", "Accounts", "Address Book Plug-Ins", "AppleMediaServices",
        "Application Scripts", "Application Support/AddressBook", "Application Support/CallHistoryDB",
        "Application Support/CallHistoryTransactions", "Application Support/CloudDocs",
        "Application Support/CrashReporter", "Application Support/Dock", "Application Support/FileProvider",
        "Application Support/iCloud", "Application Support/Knowledge", "Application Support/MobileSync/Backup",
        "Application Support/SyncServices",
        "Application Support/com.apple.sharedfilelist/com.apple.LSSharedFileList.ApplicationRecentDocuments",
        "Assistant", "Assistants", "Audio/Plug-Ins", "Audio/Presets", "Audio/Sounds", "Automator",
        "Autosave Information", "Biome", "Bluetooth",
        "Caches/com.apple.nsurlsessiond/Downloads", "Calendars", "CloudStorage", "ColorPickers", "Colors", "ColorSync",
        "Components", "Compositions", "Contacts", "ContainerManager", "Containers", "Contextual Menu Items",
        "Cookies", "CoreFollowUp", "CoreImage", "CoreMediaIO", "Daemon Containers", "Developer",
        "Developer/CoreSimulator/Caches", "Dictionaries", "DirectoryServices", "Documentation",
        "DoNotDisturb", "DriverExtensions", "DuetExpertCenter", "Extensions", "Favorites", "Filesystems",
        "Finance", "FontCollections", "Fonts", "Frameworks", "GameKit", "Graphics", "Group Containers",
        "HTTPStorages", "HomeKit", "IdentityServices", "Image Capture", "Input Methods",
        "IntelligencePlatform", "Intents", "Internet Plug-Ins", "Keyboard Layouts", "KeyboardServices",
        "Keychains", "LanguageModeling", "LaunchAgents", "LaunchDaemons", "LockdownMode",
        "Logs/CrashReporter", "Logs/DiagnosticReports/Retired", "Mail/Bundles", "Messages", "Metadata",
        "Mobile Documents", "OpenDirectory", "Passes", "PersonalizationPortrait", "Photos",
        "PreferencePanes", "Preferences/ByHost", "Printers", "PrivilegedHelperTools", "QuickLook",
        "Receipts", "Reminders", "Safari/Extensions", "Saved Application State", "Screen Savers",
        "ScriptingAdditions", "Scripts", "Security", "Services", "Sharing", "Shortcuts", "Sounds",
        "Speech", "Spelling", "Spotlight", "StagedExtensions", "StartupItems", "Suggestions",
        "SyncedPreferences", "SystemExtensions", "Translation", "Trial", "UnifiedAssetFramework",
        "Updates", "User Pictures", "Video", "Weather", "WebKit/com.apple.WebKit.WebContent",
        "WebServer", "Widgets", "Workflows",
    ]

    /// Those and every folder on the way to them, as a disk that ignores the
    /// case of a name compares them.
    private static let relative: Set<String> = {
        var all = Set<String>()
        for path in paths {
            var parts = path.lowercased().split(separator: "/")
            while !parts.isEmpty {
                all.insert(parts.joined(separator: "/"))
                parts.removeLast()
            }
        }
        return all
    }()

    /// Whether `url` is one of them below `library`, or that folder itself.
    static func contains(_ url: URL, library: URL) -> Bool {
        let path = url.standardizedFileURL.path.lowercased()
        let root = library.standardizedFileURL.path.lowercased()
        if path == root { return true }
        return path.hasPrefix(root + "/") && relative.contains(String(path.dropFirst(root.count + 1)))
    }

    static func contains(_ url: URL, home: String) -> Bool {
        libraries(home: home).contains { contains(url, library: $0) }
    }

    /// Whether a cleaning takes only what is inside `url`. Besides the folders
    /// above, these are the caches and logs of the services of macOS, and those
    /// with a bare name, which can be the system's own: an empty folder harms
    /// nobody, a missing one can stop the service that expects it.
    static func isEmptiedInPlace(_ url: URL, home: String) -> Bool {
        if contains(url, home: home) { return true }
        let name = url.lastPathComponent
        guard CleanerSupport.isProtectedBundleID(name) || !CleanerPolicy.isAttributableCacheName(name) else {
            return false
        }
        return libraries(home: home).contains { library in
            ["Caches", "Logs"].contains {
                CleanerSupport.isDirectChild(url, of: library.appendingPathComponent($0, isDirectory: true))
            }
        }
    }

    /// Where macOS keeps the crash reports of the person.
    static func crashReports(home: String) -> URL {
        URL(fileURLWithPath: home + "/Library/Logs/DiagnosticReports", isDirectory: true)
    }

    /// Makes the folder of the crash reports again for whoever lost it to an
    /// earlier cleaning, as macOS cannot. Private to the person, like the
    /// original. Anything else found under that name is left alone, and with
    /// the folder in its place this is a single look at the disk.
    static func restoreCrashReports(home: String = NSHomeDirectory()) {
        let reports = crashReports(home: home)
        guard UninstallerSupport.isConfirmedAbsent(at: reports) else { return }
        for folder in [reports.deletingLastPathComponent(), reports]
        where UninstallerSupport.isConfirmedAbsent(at: folder) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                     attributes: [.posixPermissions: 0o700])
        }
    }

    private static func libraries(home: String) -> [URL] {
        [home + "/Library", "/Library"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }
}
