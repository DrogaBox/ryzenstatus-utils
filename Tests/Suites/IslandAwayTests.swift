// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// When the island leaves the screen, and which song its lyrics belong to.
enum IslandAwayTests {
    static func run(_ suite: TestSuite) {
        var session = NotchSessionState()
        session.poweringOff = true
        suite.expect(!session.canPresent && session.canRunTimer,
                     "a logout, restart or shutdown takes the island away and leaves its timers running")
        session.poweringOff = false
        suite.expect(session.canPresent, "a cancelled one brings it back")

        lyricsLength(suite)
    }

    private static func lyricsLength(_ suite: TestSuite) {
        let start = Date(timeIntervalSinceReferenceDate: 1000)
        var length = NowPlayingLyricsLength()
        func look(_ duration: Double?, at time: Double, position: Double? = nil, title: String = "Song",
                  player: String = "com.spotify.client", unknown: Bool = false) -> Double? {
            length.resolve(title: title, artist: "Singer", album: "Record", duration: duration, bundleID: player,
                           position: unknown ? nil : position ?? time, at: start.addingTimeInterval(time))
        }
        func begin(_ duration: Double = 93.257, at time: Double = 0.25) {
            length = NowPlayingLyricsLength()
            _ = look(duration, at: time)
        }

        begin()
        suite.expect(look(89.257, at: 1.25) == 93.257, "a crossfade that shortens the song keeps its lyrics")
        suite.expect(look(89.257, at: 70, position: 40) == 93.257 && look(93.257, at: 200, position: 0) == 93.257,
                     "for as long as it plays, and when it plays again")
        suite.expect(look(85, at: 210, position: 5) == 85, "changes do not add up to a different song")
        begin()
        suite.expect(look(89.257, at: 2, position: 0.1, title: "Other") == 89.257, "another song has its own lyrics")
        begin()
        suite.expect(look(81.2, at: 2) == 81.2, "a song that is much shorter is another recording")
        begin()
        suite.expect(look(97, at: 2) == 97, "a longer one too")
        begin()
        suite.expect(look(89.257, at: 30) == 89.257, "later in the song a new length is a new recording")
        begin(at: 8)
        suite.expect(look(89.257, at: 9, position: 0) == 89.257, "so is a start from the beginning")
        begin()
        suite.expect(look(89.257, at: 1, unknown: true) == 89.257, "without a position nothing is assumed")
        length = NowPlayingLyricsLength()
        _ = look(93.257, at: 0, player: "com.apple.Music")
        suite.expect(look(89.257, at: 1, player: "com.apple.Music") == 89.257, "only Spotify does this")
        suite.expect(look(nil, at: 2) == nil, "a song without a length stays without one")
    }
}
