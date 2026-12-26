// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The one session behind lyrics and covers. What was asked for tells what is
/// being listened to, so neither the questions nor the answers reach the disk:
/// the cache lives in memory and goes with the app. No cookies either.
enum NowPlayingNetwork {
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }()

    /// Versions before 1.98 asked through the shared session, which left every
    /// album looked up in the app's cache folder. Those answers go once; the
    /// shared cache only holds what can be downloaded again.
    static func forgetAnswersOnDisk(in defaults: UserDefaults = .standard, cache: URLCache = .shared) {
        guard !defaults.bool(forKey: DefaultsKey.nowPlayingDiskAnswersForgotten) else { return }
        cache.removeAllCachedResponses()
        defaults.set(true, forKey: DefaultsKey.nowPlayingDiskAnswersForgotten)
    }
}
