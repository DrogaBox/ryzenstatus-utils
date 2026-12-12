// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreAudio
import Foundation

enum SystemWideAudioProcessorsTests {
    static func run(_ suite: TestSuite) {
        let eqd = "/Library/Application Support/eqaudio/bin/eqd"
        suite.expect(SystemWideAudioProcessors.isProcessor(executablePath: eqd),
                     "the system-wide equalizer's daemon is a processor")
        suite.expect(SystemWideAudioProcessors.isProcessor(executablePath: eqd.uppercased()),
                     "the path matches whatever its case, like the volume")
        suite.expect(!SystemWideAudioProcessors.isProcessor(executablePath: "/Applications/Music.app/Contents/MacOS/Music")
                        && !SystemWideAudioProcessors.isProcessor(executablePath: "/usr/local/bin/eqd")
                        && !SystemWideAudioProcessors.isProcessor(executablePath: nil)
                        && !SystemWideAudioProcessors.isProcessor(executablePath: ""),
                     "an app, a same-named file elsewhere or no path is not")
        suite.expect(!SystemWideAudioProcessors.isProcessor(pid: ProcessInfo.processInfo.processIdentifier)
                        && !SystemWideAudioProcessors.isProcessor(pid: 0),
                     "this process and an invalid pid are not processors")

        // Objects 10 and 11 are apps, 12 the daemon, 13 has no pid.
        let pids: [AudioObjectID: pid_t] = [10: 100, 11: 101, 12: 200]
        let pidOf: (AudioObjectID) -> pid_t? = { pids[$0] }
        let isProcessor: (pid_t) -> Bool = { $0 == 200 }
        suite.expect(SystemWideAudioProcessors.excluding([10, 11, 12, 13], pidOf: pidOf, isProcessor: isProcessor)
                        == [10, 11, 13],
                     "the mixer's process list leaves out the daemon and keeps every app in order")
        suite.expect(SystemWideAudioProcessors.processorObjects(in: [10, 11, 12, 13], pidOf: pidOf,
                                                                isProcessor: isProcessor) == [12],
                     "a global tap is told to leave out exactly the daemon")
        suite.expect(SystemWideAudioProcessors.excluding([10, 11], pidOf: pidOf, isProcessor: isProcessor) == [10, 11]
                        && SystemWideAudioProcessors.processorObjects(in: [10, 11], pidOf: pidOf,
                                                                      isProcessor: isProcessor).isEmpty,
                     "without an equalizer installed nothing changes")
    }
}
