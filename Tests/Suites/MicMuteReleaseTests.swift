// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreAudio
import Foundation

/// Unmuting while macOS fails to say which microphones there are: the app looks again twice, only
/// for the microphones it muted and can still tell apart.
enum MicMuteReleaseTests {
    static func run(_ suite: TestSuite) {
        typealias Device = MicMuteService.InputDevice
        typealias Inventory = MicMuteService.InputInventory
        typealias Discovery = MicMuteService.ReleaseDiscovery
        let desk = Device(id: 10, uid: "desk"), headset = Device(id: 20, uid: "headset")
        let gain = "\(kAudioDevicePropertyVolumeScalar):0"
        let saved = ["desk": [gain: 0.6], "headset": [gain: 0.4]]
        func start(_ inputs: Set<Device>, attempt: Int = 0) -> Discovery {
            Discovery(inputs: inputs, audioGeneration: 7, attempt: attempt)
        }
        func unresolved(_ ids: Set<AudioDeviceID>, listed: [Device] = []) -> Inventory {
            Inventory(devices: listed, unresolvedIDs: ids)
        }

        // The whole list failed: everything the app muted is looked for again, twice and no more.
        let first = start([desk, headset]).retry(in: nil, claims: ["desk", "headset"], controls: saved)
        suite.expect(first?.inputs == [desk, headset] && first?.attempt == 1 && first?.audioGeneration == 7,
                     "a failed device list is read again for every microphone the app muted")
        let second = first?.retry(in: nil, claims: ["desk", "headset"], controls: saved)
        suite.expect(second?.attempt == 2, "and once more")
        suite.expect(second.map { $0.retry(in: nil, claims: ["desk", "headset"], controls: saved) == nil } == true,
                     "but never a third time")

        // One microphone could not be read: only that one is missing.
        let partial = start([desk, headset]).retry(in: unresolved([10], listed: [headset]),
                                                   claims: ["desk", "headset"], controls: saved)
        suite.expect(partial?.inputs == [desk], "a microphone that was read is not looked for again")
        suite.expect(start([desk, headset], attempt: 1).retry(in: unresolved([10], listed: [headset]),
                                                              claims: ["desk", "headset"], controls: saved)?
                        .inputs == [desk, headset],
                     "on a second try, one that was read waits until the others are known")

        // Nothing to look for.
        suite.expect(start([desk]).retry(in: unresolved([]), claims: ["desk"], controls: saved) == nil,
                     "a microphone that was unplugged is not looked for")
        suite.expect(start([desk]).retry(in: nil, claims: [], controls: saved) == nil,
                     "a microphone that the app did not mute is left alone")
        suite.expect(start([desk]).retry(in: nil, claims: ["desk"], controls: nil) == nil
                        && start([desk]).retry(in: nil, claims: ["desk"], controls: ["desk": [:]]) == nil
                        && start([desk]).retry(in: nil, claims: ["desk"], controls: ["desk": ["1": 0.6]]) == nil,
                     "without a level to go back to, nothing is touched")
        suite.expect(start([desk, Device(id: 30, uid: "desk")]).retry(in: nil, claims: ["desk"], controls: saved) == nil,
                     "two microphones with the same name cannot be told apart, so neither is touched")

        // What is said about a headset that is still owed its level.
        suite.expect(!MicMuteService.mayHideOwedInput(unresolved([], listed: [desk]), owed: ["headset"])
                        && MicMuteService.releaseWarning(manual: false, exhausted: false, failed: false) == nil,
                     "a headset that is away waits for its return without an error")
        suite.expect(MicMuteService.mayHideOwedInput(nil, owed: ["headset"])
                        && MicMuteService.mayHideOwedInput(unresolved([20], listed: [desk]), owed: ["headset"]),
                     "a list that could not be read whole does not prove that it is away")
        suite.expect(!MicMuteService.mayHideOwedInput(nil, owed: []), "with nothing owed there is nothing to warn about")
        suite.expect(MicMuteService.releaseWarning(manual: false, exhausted: false, failed: true) == .restoreUnconfirmed
                        && MicMuteService.releaseWarning(manual: false, exhausted: true, failed: true) == .restoreExhausted
                        && MicMuteService.releaseWarning(manual: true, exhausted: true, failed: true) == .manualRestore,
                     "a real failure is still told, the one that needs the person first")
    }
}
