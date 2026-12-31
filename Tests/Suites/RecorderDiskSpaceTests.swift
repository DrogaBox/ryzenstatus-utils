// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The space a recording is allowed to use is the one of the disk it goes to.
enum RecorderDiskSpaceTests {
    static func run(_ suite: TestSuite) {
        for estimate: Int64? in [nil, -1, 0] {
            func space(_ raw: Int?) -> Int64 { RecorderTakeStore.availableBytes(important: estimate, raw: raw) }
            suite.expect(space(nil) == 0 && space(-1) == 0 && space(0) == 0, "unknown space is never taken for free")
            suite.expect(RecorderSupport.canStart(freeBytes: space(2_000_000_000))
                         && !RecorderSupport.canStart(freeBytes: space(1_999_999_999)),
                         "a disk without an estimate starts with 2 GB")
        }
        suite.expect(RecorderTakeStore.availableBytes(important: 2_000_000_000, raw: 10) == 2_000_000_000
                     && RecorderTakeStore.availableBytes(important: 1, raw: 3_000_000_000) == 1,
                     "the estimate of the system comes first when there is one")

        // Something else can fill the disk faster than purgeable files go.
        let estimate: Int64 = 3_000_000_000
        suite.expect(RecorderSupport.isTight(physicalBytes: 0) && RecorderSupport.isTight(physicalBytes: 249_999_999)
                     && !RecorderSupport.isTight(physicalBytes: 250_000_000)
                     && RecorderSupport.shouldStopForDisk(freeBytes: estimate, tightLooks: 3),
                     "space that could be made does not keep a recording going on a disk without real room")
        suite.expect(!RecorderSupport.shouldStopForDisk(freeBytes: estimate, tightLooks: 2),
                     "one low reading while macOS clears files does not end a good recording")
        suite.expect(!RecorderSupport.canStart(freeBytes: estimate, physicalBytes: 499_999_999)
                     && RecorderSupport.canStart(freeBytes: estimate, physicalBytes: 500_000_000),
                     "one that would stop at once does not start")
        suite.expect(!RecorderSupport.isTight(physicalBytes: nil)
                     && RecorderSupport.canStart(freeBytes: estimate, physicalBytes: nil)
                     && RecorderSupport.shouldStopForDisk(freeBytes: 499_999_999)
                     && !RecorderSupport.canStart(freeBytes: 1_999_999_999, physicalBytes: estimate),
                     "a disk that does not say leaves it to the estimate, which still counts")

        let manager = FileManager.default
        let parent = manager.temporaryDirectory.appendingPathComponent("recorder-space-\(UUID().uuidString)",
                                                                       isDirectory: true)
        let store = RecorderTakeStore(root: parent.appendingPathComponent("App/Recordings", isDirectory: true))
        defer { try? manager.removeItem(at: parent) }
        suite.expect(store.freeBytes() > 0 && (store.physicalBytes() ?? 0) > 0 && !manager.fileExists(atPath: parent.path),
                     "before the first recording the disk is found, and no folder is made")
        do {
            try manager.createDirectory(at: parent, withIntermediateDirectories: true)
            let app = parent.appendingPathComponent("App")
            try manager.createSymbolicLink(at: app, withDestinationURL: manager.temporaryDirectory)
            suite.expect(store.freeBytes() > 0, "a folder that is a link is followed")
            try manager.removeItem(at: app)
            try manager.createSymbolicLink(at: app, withDestinationURL: parent.appendingPathComponent("gone"))
            suite.expect(store.freeBytes() == 0, "a link to a disk that is not there has no space")
            try manager.removeItem(at: app)
            try Data([1]).write(to: app)
            suite.expect(store.freeBytes() == 0 && store.physicalBytes() == nil, "a file in the way does not answer with the space of another disk")
        } catch {
            suite.expect(false, "the folders of the test are made: \(error)")
        }
    }
}
