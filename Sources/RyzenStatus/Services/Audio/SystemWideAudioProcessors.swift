// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreAudio
import Darwin
import Foundation

/// Background processes that take the whole system's sound, process it and
/// play it on, such as a system-wide equalizer: apps play to its virtual
/// "(EQ)" output, and its daemon reads that device and plays the result to
/// the real speakers.
///
/// Such a daemon has no app of its own, so the mixer would file it under
/// Other Audio, and a tap on it would send already-processed sound back into
/// the virtual device it reads, or mute every app at once. A global tap would
/// hear it on top of the apps it carries. So these processes are never
/// listed, tapped or recorded: the apps they carry are, as with any output.
enum SystemWideAudioProcessors {
    /// Executables known to work this way.
    static let executablePaths: Set<String> = [
        "/Library/Application Support/eqaudio/bin/eqd",
    ]

    /// The volume is case-insensitive by default, so the comparison is too.
    static func isProcessor(executablePath: String?) -> Bool {
        guard let path = executablePath?.lowercased(), !path.isEmpty else { return false }
        return executablePaths.contains { $0.lowercased() == path }
    }

    static func isProcessor(pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
        return isProcessor(executablePath: String(cString: buffer))
    }

    /// The process objects that belong to the apps, without the processors.
    static func excluding(_ objects: [AudioObjectID],
                          pidOf: (AudioObjectID) -> pid_t? = pid(of:),
                          isProcessor: (pid_t) -> Bool = isProcessor(pid:)) -> [AudioObjectID] {
        objects.filter { object in
            guard let pid = pidOf(object) else { return true }
            return !isProcessor(pid)
        }
    }

    /// The processors' own objects, for a global tap to leave out.
    static func processorObjects(in objects: [AudioObjectID],
                                 pidOf: (AudioObjectID) -> pid_t? = pid(of:),
                                 isProcessor: (pid_t) -> Bool = isProcessor(pid:)) -> [AudioObjectID] {
        objects.filter { object in pidOf(object).map(isProcessor) ?? false }
    }

    static func pid(of object: AudioObjectID) -> pid_t? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var pid: pid_t = -1
        var size = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &pid) == noErr, pid > 0 else { return nil }
        return pid
    }
}
