// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// What is being listened to stays out of the disk, and every option the Now
/// Playing panel follows can be changed from Settings.
enum NowPlayingNetworkTests {
    static func run(_ suite: TestSuite) {
        let configuration = NowPlayingNetwork.session.configuration
        suite.expect((configuration.urlCache?.diskCapacity ?? 0) == 0, "lyrics and covers are never cached on disk")
        suite.expect(configuration.httpShouldSetCookies == false, "lyrics and covers carry no cookies")

        let folder = "Sources/RyzenStatus/Services/NowPlaying"
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasSuffix(".swift") }
        suite.expect(files.count > 5, "the Now Playing sources are read")
        for file in files {
            let source = (try? String(contentsOfFile: "\(folder)/\(file)", encoding: .utf8)) ?? ""
            suite.expect(!source.contains("URLSession.shared"), "\(file) does not ask through the session that writes to disk")
        }
        forgetsOnce(suite)
        everyOptionHasAControl(suite)
    }

    private static func forgetsOnce(_ suite: TestSuite) {
        let name = "NowPlayingNetworkTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: name),
              let url = URL(string: "https://example.invalid/album"),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                             headerFields: ["Cache-Control": "max-age=3600"]) else {
            suite.expect(false, "the cleanup can be tried")
            return
        }
        defer { defaults.removePersistentDomain(forName: name) }
        let cache = URLCache(memoryCapacity: 1 << 20, diskCapacity: 0)
        let request = URLRequest(url: url)
        let answer = CachedURLResponse(response: response, data: Data("album".utf8))

        cache.storeCachedResponse(answer, for: request)
        suite.expect(cache.cachedResponse(for: request) != nil, "an old answer is there before the cleanup")
        NowPlayingNetwork.forgetAnswersOnDisk(in: defaults, cache: cache)
        suite.expect(cache.cachedResponse(for: request) == nil, "the first launch takes the old answers away")

        cache.storeCachedResponse(answer, for: request)
        NowPlayingNetwork.forgetAnswersOnDisk(in: defaults, cache: cache)
        suite.expect(cache.cachedResponse(for: request) != nil, "later launches leave the shared cache alone")
    }

    private static func everyOptionHasAControl(_ suite: TestSuite) {
        let page = (try? String(contentsOfFile: "Sources/RyzenStatus/UI/Settings/NowPlayingSettings.swift",
                                encoding: .utf8)) ?? ""
        for key in ["nowPlayingAnimatedArtwork", "nowPlayingAnimatedArtworkQuality", "nowPlayingTheme",
                    "nowPlayingArtworkColorIntensity", "nowPlayingArtworkBlend"] {
            guard let line = page.components(separatedBy: "\n").first(where: { $0.contains("DefaultsKey.\(key))") }),
                  let name = line.components(separatedBy: "private var ").last?
                      .components(separatedBy: CharacterSet(charactersIn: ": =")).first else {
                suite.expect(false, "\(key) is on the Now Playing page")
                continue
            }
            suite.expect(page.contains("$\(name)"), "\(key) has a control on the Now Playing page")
        }
    }
}
