// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// Every judgment call of the cleaner in one place: what starts checked in
/// the review list and what never even appears. The rule of thumb is that a
/// find is pre checked only when the evidence is strong and rebuilding the
/// data is cheap; anything based on guessing starts unchecked and waits for
/// the user's eye.
enum CleanerPolicy {
    /// Leftovers are an educated guess against the installed apps oracle, so
    /// they start unchecked and the interface explains what they are.
    static let precheckLeftovers = false

    /// An orphaned startup item needs two independent signals (every
    /// executable gone AND no living owner for its label), so these start
    /// checked; they are the ghosts in Login Items and Extensions.
    static let precheckLoginItems = true

    /// Logs are diagnostic text apps rewrite freely.
    static let precheckLogs = true

    /// Relative to the home folder. Only ever offered when they exist. Build
    /// products and simulator caches regenerate on the next build, so these
    /// start checked.
    ///
    /// Only paths that the general cache scan cannot reach live here. The
    /// toolchain caches that sit inside `~/Library/Caches` (go-build, pip,
    /// Homebrew) are offered once by that scan, so they are kept out of
    /// this list: one path, one row, one decision.
    static let derivedDataPath = "/Library/Developer/Xcode/DerivedData"
    static let developerJunkPaths: [String] = [
        derivedDataPath,
        "/Library/Developer/Xcode/DocumentationCache",
        "/Library/Developer/CoreSimulator/Caches",
    ]

    /// Xcode writes its build products while it is open, and a build breaks
    /// when they go. They then start unchecked.
    static func precheckDeveloperPath(_ path: String, xcodeRunning: Bool) -> Bool {
        developerJunkPaths.contains(path) && (path != derivedDataPath || !xcodeRunning)
    }

    /// Developer folders that only the person can decide about, so they start
    /// unchecked and an unattended cleaning never takes them.
    ///
    /// The DeviceSupport folders hold debug symbols that quietly grow to tens
    /// of gigabytes, but Xcode makes them again only with the same device
    /// connected. The others are toolchain caches outside `~/Library/Caches`
    /// whose removal forces a re-download of the user's modules, gems, crates
    /// or uv archives, and an offline machine cannot fetch them again.
    static let developerJunkPathsUnchecked: [String] = [
        "/Library/Developer/Xcode/iOS DeviceSupport",
        "/Library/Developer/Xcode/watchOS DeviceSupport",
        "/Library/Developer/Xcode/tvOS DeviceSupport",
        "/.cache/uv",
        "/go/pkg/mod",
        "/.bundle/cache",
        "/.cargo/registry/cache",
        "/.cargo/git/db",
    ]

    /// Device backups are the user's safety net: enormous, ancient, and the
    /// other classic tenant of "Other" storage, but never a machine's call
    /// to delete. Every find waits unchecked for the user's eye.
    static let precheckDeviceBackups = false

    /// Forgotten screenshots sit in the user's own folders, so they are
    /// only ever offered, never pre checked: the size is the useful part.
    static let precheckScreenshots = false

    /// Rows an open group of results draws at first, and how many more each
    /// request adds. Few enough that a group of thousands opens at once, and
    /// more than anybody reviews by eye.
    static let resultRowPage = 100

    static func resultRowLimit(extraPages: Int) -> Int {
        resultRowPage * (min(max(0, extraPages), 1_000_000) + 1)
    }

    /// How long a screenshot must go untouched to count as forgotten. Zero
    /// turns the search off.
    static let screenshotAgeChoices = [7, 14, 30, 60, 90]
    static let defaultScreenshotAgeDays = 30

    static func sanitizedScreenshotAgeDays(_ raw: Int) -> Int {
        raw <= 0 ? 0 : min(raw, 3650)
    }

    /// Cache folders that never appear in the list at all: this app's own
    /// data and entries known to break things when removed (audio output
    /// loss, blank Settings panels, service sign outs, plugin licensing),
    /// each learned the hard way by the cleaners that came before.
    private static let hiddenCachePrefixes = [
        "com.ryzenstatus",
        "CloudKit", "com.apple.bird",
        "com.apple.coreaudio", "com.apple.audio.", "coreaudiod",
        "com.apple.systempreferences", "com.apple.controlcenter",
        "com.apple.finder", "com.apple.dock",
        "com.apple.FontRegistry", "com.apple.ATS",
        "com.apple.akd", "com.apple.AuthKit",
        "com.paceap.", "com.native-instruments", "com.fabfilter",
        // This cache also holds installed customizations that cannot be rebuilt.
        "com.spotify.client",
    ]

    /// Third party caches whose content the user paid bandwidth or setup
    /// for (offline media, model and browser downloads): shown, never pre
    /// checked.
    private static let sensitiveCachePrefixes = [
        "ms-playwright",
    ]

    static func isExcludedCacheEntry(_ name: String, audioPluginIDs: Set<String> = []) -> Bool {
        let lowered = name.lowercased()
        // A localization name is not evidence of disposable data. Keep the
        // leftover exclusion when the same entry is visited as caches or logs.
        if lowered.hasSuffix(".localized") { return true }
        if hiddenCachePrefixes.contains(where: { lowered.hasPrefix($0.lowercased()) }) { return true }
        // A plugin can keep its activation in a cache named for its bundle.
        // Other apps from the same vendor still have ordinary caches.
        return !audioPluginIDs.isEmpty && CleanerSupport.looksLikeBundleID(name)
            && CleanerSupport.isOwned(candidate: name, byInstalled: audioPluginIDs)
    }

    /// Plain named cache folders known to be pure downloads or build junk;
    /// anything plain named outside this list stays unchecked because bare
    /// names cannot be attributed (some are the system's own, like the maps
    /// tile cache).
    private static let safePlainNameCaches: Set<String> = [
        "go-build", "homebrew", "pip", "node-gyp", "yarn", "npm", "google",
        "electron", "cypress", "typescript", "puppeteer",
    ]

    /// Whether the name alone says that a folder of caches or logs belongs to
    /// some app or tool, and not to the system.
    static func isAttributableCacheName(_ name: String) -> Bool {
        CleanerSupport.looksLikeBundleID(name) || safePlainNameCaches.contains(name.lowercased())
    }

    /// Apple's own caches are safe to remove but the system rebuilds them
    /// eagerly (slower first launches, re indexing), so they are listed for
    /// the willing and pre checked for nobody. Third party caches start
    /// checked unless they hold content worth keeping, and plain named
    /// folders only when they are known download or build caches.
    static func precheckCacheEntry(_ name: String, audioPluginIDs: Set<String> = []) -> Bool {
        guard !isExcludedCacheEntry(name, audioPluginIDs: audioPluginIDs) else { return false }
        let lowered = name.lowercased()
        if sensitiveCachePrefixes.contains(where: { lowered.hasPrefix($0.lowercased()) }) { return false }
        if CleanerSupport.looksLikeBundleID(name) {
            return !lowered.hasPrefix("com.apple.")
        }
        return safePlainNameCaches.contains(lowered)
    }
}
