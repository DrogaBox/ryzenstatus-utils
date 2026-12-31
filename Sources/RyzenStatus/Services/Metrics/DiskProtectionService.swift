// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import Combine
import DiskArbitration
import Foundation
import IOKit

enum DiskEjectState: Equatable {
    case ejecting
    case ready
    case failed(String)
}

final class DiskProtectionService: ObservableObject {
    static let shared = DiskProtectionService()

    @Published private(set) var states: [String: DiskEjectState] = [:]
    @Published private(set) var excludedVolumes: [String] = []

    private init() {
        reloadExclusions()
    }

    func reloadExclusions() {
        let raw = UserDefaults.standard.stringArray(forKey: DefaultsKey.diskEjectExcludedVolumes) ?? []
        let sanitized = Defaults.sanitizedDiskExclusionList(raw)
        if raw != sanitized {
            UserDefaults.standard.set(sanitized, forKey: DefaultsKey.diskEjectExcludedVolumes)
        }
        excludedVolumes = sanitized
    }

    func addExcludedVolume(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard !excludedVolumes.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else { return }
        let updated = Defaults.sanitizedDiskExclusionList(excludedVolumes + [trimmed])
        UserDefaults.standard.set(updated, forKey: DefaultsKey.diskEjectExcludedVolumes)
        excludedVolumes = updated
    }

    func removeExcludedVolume(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let updated = excludedVolumes.filter { $0.caseInsensitiveCompare(trimmed) != .orderedSame }
        UserDefaults.standard.set(updated, forKey: DefaultsKey.diskEjectExcludedVolumes)
        excludedVolumes = updated
    }

    func isExcluded(disk: DiskDeviceReading) -> Bool {
        guard !excludedVolumes.isEmpty else { return false }
        let set = Set(excludedVolumes.map { $0.lowercased() })
        return QuickTogglesSupport.isExcluded(volumeName: disk.name,
                                              volumeUUID: disk.volumeUUID,
                                              mountPath: disk.mountPath,
                                              excludedVolumes: set)
    }

    func state(for disk: DiskDeviceReading) -> DiskEjectState? {
        states[disk.id]
    }

    func ejectAll(_ disks: [DiskDeviceReading]) {
        uniqueEjectableDisks(from: disks).forEach(eject)
    }

    func eject(_ disk: DiskDeviceReading) {
        guard disk.canEject else { return }
        DispatchQueue.main.async {
            self.states[disk.id] = .ejecting
        }
        let volumeURL = URL(fileURLWithPath: disk.mountPath)
        DispatchQueue.global(qos: .utility).async {
            // Once the volume is gone nothing says which drive it was on.
            let drives = Self.drives(under: [volumeURL])
            do {
                try NSWorkspace.shared.unmountAndEjectDevice(at: volumeURL)
                let refusal = Self.stopDrives(drives)
                self.complete(diskID: disk.id, state: refusal.map(DiskEjectState.failed) ?? .ready)
            } catch {
                self.ejectWithDiskArbitration(disk, fallbackError: error)
            }
        }
    }

    private func ejectWithDiskArbitration(_ disk: DiskDeviceReading, fallbackError: Error) {
        guard let ejectBSDName = disk.ejectBSDName else {
            complete(diskID: disk.id, state: .failed(fallbackError.localizedDescription))
            return
        }
        Self.ejectWhole(ejectBSDName) { answer in
            switch answer {
            case .done: self.complete(diskID: disk.id, state: .ready)
            case let .refused(message, _): self.complete(diskID: disk.id, state: .failed(message))
            case .unreachable: self.complete(diskID: disk.id, state: .failed(fallbackError.localizedDescription))
            }
        }
    }

    // MARK: - Whole drives

    fileprivate enum DriveAnswer {
        case done, refused(message: String, isUnsupported: Bool), unreachable
    }

    /// Unmounts what is left on a drive and ejects it. Nothing is forced: a
    /// volume with open files refuses. `containers` are disks that APFS made up
    /// on it, to unmount before. Answers once, on a queue of its own.
    fileprivate static func ejectWhole(_ drive: String, containers: [String] = [], then answer: @escaping (DriveAnswer) -> Void) {
        guard let session = DASessionCreate(kCFAllocatorDefault) else { return answer(.unreachable) }
        let queue = DispatchQueue(label: "com.ryzenstatus.utils.disk-eject.\(drive)", qos: .utility)
        DASessionSetDispatchQueue(session, queue)
        guard let daDisk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, "/dev/\(drive)") else {
            DASessionSetDispatchQueue(session, nil)
            return answer(.unreachable)
        }
        let first = containers.compactMap { DADiskCreateFromBSDName(kCFAllocatorDefault, session, "/dev/\($0)") }
        DiskEjectContext(session: session, disk: daDisk, unmounting: first + [daDisk], answer: answer).next()
    }

    /// The physical drives that hold these mounted volumes. Asked before they
    /// are unmounted.
    static func drives(under volumes: [URL]) -> Set<String> {
        let paths = Set(volumes.map(\.path))
        return mountedDisks().filter { paths.contains($0.path) }
            .reduce(into: []) { $0.formUnion(drives(holding: $1.bsdName) ?? []) }
    }

    /// The system ejects only media that says it can be removed. Any other
    /// external drive just loses its volumes and a hard disk keeps spinning,
    /// so once nothing on it is in use it is told to stop. Returns why one of
    /// them refused, or nil. Waits for the drives: off the main thread.
    static func stopDrives(_ drives: Set<String>) -> String? {
        guard !drives.isEmpty else { return nil }
        var held = Set<String>()
        for mount in mountedDisks() where mount.isVisible {
            // Without knowing where a volume is, no drive is known to be free.
            guard let its = Self.drives(holding: mount.bsdName) else { return nil }
            held.formUnion(its)
        }
        var refusal: String?
        for drive in DiskSupport.drivesToStop(drives, held: held, media: media(of:)) {
            let mounts = mountedDisks().filter { Self.drives(holding: $0.bsdName)?.contains(drive) == true }
            let hidden = DiskSupport.hiddenContainers(mounts.map { ($0.bsdName, $0.isVisible) }, of: drive)
            let answered = DispatchSemaphore(value: 0)
            ejectWhole(drive, containers: hidden) { answer in
                // One that cannot stop has nothing mounted: safe as it is.
                if case let .refused(message, isUnsupported) = answer, !isUnsupported { refusal = message }
                answered.signal()
            }
            answered.wait()
        }
        return refusal
    }

    /// Volumes on a disk, from the kernel's own table. Hidden ones, such as
    /// the snapshots of Time Machine, are not somebody's volume in use.
    private static func mountedDisks() -> [(path: String, bsdName: String, isVisible: Bool)] {
        NetworkVolume.mountTable().compactMap { mount in
            var mount = mount
            let from = withUnsafeBytes(of: &mount.f_mntfromname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            guard from.hasPrefix("/dev/disk") else { return nil }
            let path = withUnsafeBytes(of: &mount.f_mntonname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
            return (path, String(from.dropFirst(5)), mount.f_flags & UInt32(MNT_DONTBROWSE) == 0)
        }
    }

    /// The whole disks at the top, above a partition and above the disk that
    /// APFS makes up for its container. Nil when the disk is not there.
    static func drives(holding bsdName: String) -> Set<String>? {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, bsdName))
        guard entry != 0 else { return nil }
        defer { IOObjectRelease(entry) }
        let found = topDisks(from: entry)
        return found.isEmpty ? nil : found
    }

    private static func topDisks(from entry: io_registry_entry_t) -> Set<String> {
        var above = Set<String>()
        var parents = io_iterator_t()
        if IORegistryEntryGetParentIterator(entry, kIOServicePlane, &parents) == KERN_SUCCESS {
            defer { IOObjectRelease(parents) }
            while case let parent = IOIteratorNext(parents), parent != 0 {
                above.formUnion(topDisks(from: parent))
                IOObjectRelease(parent)
            }
        }
        guard above.isEmpty, IOObjectConformsTo(entry, "IOMedia") != 0,
              property("Whole", of: entry) as? Bool == true,
              let name = property("BSD Name", of: entry) as? String else { return above }
        return [name]
    }

    private static func property(_ key: String, of entry: io_registry_entry_t) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private static func media(of drive: String) -> DiskSupport.DriveMedia? {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, "/dev/\(drive)"),
              let facts = DADiskCopyDescription(disk) as? [CFString: Any] else { return nil }
        return DiskSupport.DriveMedia(isInternal: facts[kDADiskDescriptionDeviceInternalKey] as? Bool,
                                      isRemovable: facts[kDADiskDescriptionMediaRemovableKey] as? Bool,
                                      isEjectable: facts[kDADiskDescriptionMediaEjectableKey] as? Bool,
                                      bus: facts[kDADiskDescriptionDeviceProtocolKey] as? String)
    }

    private func uniqueEjectableDisks(from disks: [DiskDeviceReading]) -> [DiskDeviceReading] {
        var seen = Set<String>()
        return disks.filter { disk in
            guard disk.canEject, let id = disk.ejectBSDName else { return false }
            guard !isExcluded(disk: disk) else { return false }
            return seen.insert(id).inserted
        }
    }

    fileprivate func complete(diskID: String, state: DiskEjectState) {
        DispatchQueue.main.async {
            self.states[diskID] = state
        }
    }

    fileprivate static func message(for dissenter: DADissenter) -> String {
        if let statusString = DADissenterGetStatusString(dissenter) {
            let text = statusString as String
            if !text.isEmpty { return text }
        }
        return "Disk Arbitration \(DADissenterGetStatus(dissenter))"
    }
}

private final class DiskEjectContext {
    let session: DASession
    let disk: DADisk
    private var unmounting: [DADisk]
    let answer: (DiskProtectionService.DriveAnswer) -> Void

    init(session: DASession, disk: DADisk, unmounting: [DADisk],
         answer: @escaping (DiskProtectionService.DriveAnswer) -> Void) {
        self.session = session
        self.disk = disk
        self.unmounting = unmounting
        self.answer = answer
    }

    /// The next step, holding on to this object until its callback.
    func next() {
        let context = Unmanaged.passRetained(self).toOpaque()
        guard !unmounting.isEmpty else {
            DADiskEject(disk, DADiskEjectOptions(kDADiskEjectOptionDefault), diskEjectCallback, context)
            return
        }
        DADiskUnmount(unmounting.removeFirst(), DADiskUnmountOptions(kDADiskUnmountOptionWhole),
                      diskUnmountCallback, context)
    }

    func refuse(_ dissenter: DADissenter) {
        answer(.refused(message: DiskProtectionService.message(for: dissenter),
                        isUnsupported: DiskSupport.meansUnsupported(DADissenterGetStatus(dissenter))))
    }

    deinit {
        DASessionSetDispatchQueue(session, nil)
    }
}

private func diskUnmountCallback(_ disk: DADisk,
                                 _ dissenter: DADissenter?,
                                 _ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let box = Unmanaged<DiskEjectContext>.fromOpaque(context).takeRetainedValue()
    if let dissenter { box.refuse(dissenter) } else { box.next() }
}

private func diskEjectCallback(_ disk: DADisk,
                               _ dissenter: DADissenter?,
                               _ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let box = Unmanaged<DiskEjectContext>.fromOpaque(context).takeRetainedValue()
    if let dissenter { box.refuse(dissenter) } else { box.answer(.done) }
}
