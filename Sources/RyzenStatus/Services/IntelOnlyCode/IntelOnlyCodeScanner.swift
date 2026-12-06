// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Darwin
import Foundation

/// Intel code that other apps bundle and that misbehaves on AMD processors.
enum IntelOnlyCodeKind: String, CaseIterable, Sendable {
    /// Intel MKL up to 2023 picks its slowest path, or a broken one, unless
    /// `mkl_serv_intel_cpu_true` says the processor is Intel. MKL 2025 no
    /// longer has the symbol, so only the affected releases match.
    case mklProcessorCheck
    /// The Intel compiler's `__intel_fast_memset` / `__intel_fast_memcpy`
    /// in their processor-dispatching form, which crashes some apps on AMD
    /// processors. Builds where the routine is a plain jump to the generic
    /// copy carry the name too and are left out.
    case intelFastMemory
}

/// Finds files in other apps that carry `IntelOnlyCodeKind` code. Read only:
/// files are opened for reading and mapped, nothing is written, re-signed or
/// launched. The pure parts (candidate filter, classification, grouping) are
/// separate from the walk so they can be tested on made-up bytes.
enum IntelOnlyCodeScanner {
    /// A folder to scan. Files under a root with an `ownerName` are reported
    /// as one entry with that name (Discord keeps its modules outside the
    /// app, one folder per version).
    struct Root: Equatable, Sendable {
        let url: URL
        let ownerName: String?

        init(_ url: URL, ownerName: String? = nil) {
            self.url = url
            self.ownerName = ownerName
        }
    }

    struct Finding: Equatable, Sendable {
        let file: URL
        let kinds: Set<IntelOnlyCodeKind>
        let root: Root
    }

    /// One app (or plug-in, or module folder) with the files that matched.
    struct App: Identifiable, Equatable, Sendable {
        var id: String { url.path }
        let name: String
        let url: URL
        let kinds: Set<IntelOnlyCodeKind>
        let files: [URL]

        /// File paths relative to the app, for display.
        var relativeFilePaths: [String] {
            let prefix = url.path + "/"
            return files.map { $0.path.hasPrefix(prefix) ? String($0.path.dropFirst(prefix.count)) : $0.lastPathComponent }
        }

        /// What Reveal in Finder selects: the app or plug-in bundle itself,
        /// or the matched files when the owner is a plain folder (Discord's
        /// modules), where the folder alone would say little.
        var revealTargets: [URL] {
            url.pathExtension.isEmpty ? files : [url]
        }
    }

    /// The fixes to offer for what a scan found, in display order.
    enum Fix: Hashable, Sendable {
        /// IntelMKLFixup.kext is loaded: say the MKL check is handled.
        case fixupLoaded
        /// Recommend IntelMKLFixup.kext for the MKL check.
        case intelMKLFixup
        /// IntelMKLFixup does not cover the compiler memory routines.
        case fastMemoryNote
        /// The on-disk patcher, the only option for the memory routines.
        case friendlyAMD
    }

    static func fixes(for kinds: Set<IntelOnlyCodeKind>, fixupLoaded: Bool) -> [Fix] {
        var fixes: [Fix] = []
        let mkl = kinds.contains(.mklProcessorCheck)
        let fastMemory = kinds.contains(.intelFastMemory)
        if mkl { fixes.append(fixupLoaded ? .fixupLoaded : .intelMKLFixup) }
        if fastMemory { fixes.append(.fastMemoryNote) }
        if fastMemory || (mkl && !fixupLoaded) { fixes.append(.friendlyAMD) }
        return fixes
    }

    struct Result: Equatable, Sendable {
        let apps: [App]
        let checkedFiles: Int
    }

    static let mklProcessorCheckSymbol = "mkl_serv_intel_cpu_true"
    static let fastMemoryPrefixes = ["intel_fast_memset", "intel_fast_memcpy"]

    /// Smaller files cannot hold the code; larger ones are not libraries.
    static let minimumFileSize: Int64 = 4 * 1024
    static let maximumFileSize: Int64 = 2 * 1024 * 1024 * 1024

    private static let libraryExtensions: Set<String> = ["dylib", "so", "node", "bundle"]
    private static let bundleExtensions: Set<String> = ["app", "component", "vst", "vst3", "aaxplugin", "plugin", "bundle"]

    /// Byte strings searched in the string table before any symbol is decoded.
    private static let markers: [[UInt8]] = [Array(mklProcessorCheckSymbol.utf8), Array("intel_fast_mem".utf8)]

    /// The dispatching entry of the fast memory routines: padding, then
    /// `push rsi; call` into the processor check a few bytes ahead. This is
    /// the sequence the known on-disk fix rewrites, so a file without it has
    /// nothing that fix would change.
    static let fastMemoryDispatchPatterns: [[UInt8]] = {
        var patterns: [[UInt8]] = []
        for padding: UInt8 in [0xFF, 0x90] {
            for distance: UInt8 in [0x6A, 0x5A, 0x4A, 0x3A] {
                patterns.append([padding, padding, padding, padding, 0x56, 0xE8, distance, 0x00, 0x00, 0x00])
            }
        }
        return patterns
    }()

    // MARK: - Roots

    /// The folders where the affected code is known to live: apps, Discord's
    /// downloaded modules (its Krisp noise suppression) and audio plug-ins.
    static func defaultRoots(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [Root] {
        let support = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        return [
            Root(URL(fileURLWithPath: "/Applications", isDirectory: true)),
            Root(home.appendingPathComponent("Applications", isDirectory: true)),
            Root(support.appendingPathComponent("discord", isDirectory: true), ownerName: "Discord"),
            Root(support.appendingPathComponent("discordcanary", isDirectory: true), ownerName: "Discord Canary"),
            Root(support.appendingPathComponent("discordptb", isDirectory: true), ownerName: "Discord PTB"),
            Root(URL(fileURLWithPath: "/Library/Audio/Plug-Ins", isDirectory: true)),
            Root(home.appendingPathComponent("Library/Audio/Plug-Ins", isDirectory: true)),
        ]
    }

    // MARK: - Pure parts

    /// The cheap filter before a file is opened: library-like names or the
    /// executable bit, within the size bounds.
    static func isCandidate(name: String, size: Int64, isExecutable: Bool) -> Bool {
        guard size >= minimumFileSize, size <= maximumFileSize else { return false }
        if isExecutable { return true }
        let ext = (name as NSString).pathExtension.lowercased()
        return libraryExtensions.contains(ext)
    }

    /// The kinds a list of symbols shows. Only definitions count: the file
    /// that defines the routine carries the code, a file importing it is
    /// reported through the library that defines it.
    static func kinds(for symbols: [MachOSymbolTable.Symbol]) -> Set<IntelOnlyCodeKind> {
        var kinds = Set<IntelOnlyCodeKind>()
        for symbol in symbols where symbol.isDefined {
            let bare = symbol.name.drop { $0 == "_" }
            if bare == mklProcessorCheckSymbol {
                kinds.insert(.mklProcessorCheck)
            } else if fastMemoryPrefixes.contains(where: { bare.hasPrefix($0) }) {
                kinds.insert(.intelFastMemory)
            }
        }
        return kinds
    }

    /// The kinds in a whole file's bytes, read from the x86_64 image's symbol
    /// table. Empty for anything that is not a Mach-O with an x86_64 image.
    static func classify(_ bytes: UnsafeRawBufferPointer) -> Set<IntelOnlyCodeKind> {
        guard let strings = MachOSymbolTable.x86_64StringTable(in: bytes), !strings.isEmpty,
              contains(markers, in: bytes, range: strings) else { return [] }
        let symbols = MachOSymbolTable.x86_64Symbols(in: bytes) { name in
            let bare = name.drop { $0 == "_" }
            return bare == mklProcessorCheckSymbol || fastMemoryPrefixes.contains { bare.hasPrefix($0) }
        } ?? []
        var kinds = kinds(for: symbols)
        if kinds.contains(.intelFastMemory) {
            let image = MachOSymbolTable.x86_64Image(in: bytes) ?? 0..<0
            if !contains(fastMemoryDispatchPatterns, in: bytes, range: image) {
                kinds.remove(.intelFastMemory)
            }
        }
        return kinds
    }

    /// Whether any of `needles` occurs inside `range` of `bytes`.
    static func contains(_ needles: [[UInt8]], in bytes: UnsafeRawBufferPointer, range: Range<Int>) -> Bool {
        guard let base = bytes.baseAddress, !range.isEmpty,
              range.lowerBound >= 0, range.upperBound <= bytes.count else { return false }
        let haystack = base + range.lowerBound
        return needles.contains { needle in
            needle.withUnsafeBytes { memmem(haystack, range.count, $0.baseAddress, $0.count) != nil }
        }
    }

    static func classify(_ data: Data) -> Set<IntelOnlyCodeKind> {
        data.withUnsafeBytes { classify($0) }
    }

    /// Groups findings by the app, plug-in or module folder that holds them.
    /// The outermost bundle under the root wins, so a helper app inside an
    /// app is reported as the app the user knows.
    static func group(_ findings: [Finding]) -> [App] {
        var order: [String] = []
        var owners: [String: (name: String, url: URL, kinds: Set<IntelOnlyCodeKind>, files: [URL])] = [:]
        for finding in findings {
            let owner = self.owner(of: finding.file, in: finding.root)
            let key = owner.url.path
            if owners[key] == nil {
                order.append(key)
                owners[key] = (owner.name, owner.url, [], [])
            }
            owners[key]?.kinds.formUnion(finding.kinds)
            owners[key]?.files.append(finding.file)
        }
        return order.compactMap { key in
            owners[key].map { App(name: $0.name, url: $0.url, kinds: $0.kinds,
                                  files: $0.files.sorted { $0.path < $1.path }) }
        }
        .sorted { lhs, rhs in
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.url.path < rhs.url.path : order == .orderedAscending
        }
    }

    static func owner(of file: URL, in root: Root) -> (name: String, url: URL) {
        let rootPath = root.url.standardizedFileURL.path
        let filePath = file.standardizedFileURL.path
        if let ownerName = root.ownerName { return (ownerName, root.url) }
        guard filePath.hasPrefix(rootPath + "/") else { return (file.lastPathComponent, file) }
        let components = filePath.dropFirst(rootPath.count + 1).split(separator: "/").map(String.init)
        var url = root.url
        for component in components.dropLast() {
            url.appendPathComponent(component)
            let ext = (component as NSString).pathExtension.lowercased()
            if bundleExtensions.contains(ext) {
                return ((component as NSString).deletingPathExtension, url)
            }
        }
        guard components.count > 1 else { return (file.lastPathComponent, file) }
        let first = components[0]
        return (first, root.url.appendingPathComponent(first, isDirectory: true))
    }

    // MARK: - Walk

    /// Walks the roots and classifies every candidate file. Symbolic links
    /// are never followed, so a link loop cannot trap the walk, and a file
    /// reachable twice through hard links is read once. Returns `nil` when
    /// `isCancelled` turns true.
    static func scan(roots: [Root],
                     progress: (Int) -> Void = { _ in },
                     isCancelled: () -> Bool = { false }) -> Result? {
        var findings: [Finding] = []
        var seen = Set<FileIdentity>()
        var checked = 0
        let manager = FileManager()
        for root in roots {
            guard let walker = manager.enumerator(at: root.url, includingPropertiesForKeys: nil,
                                                  options: [], errorHandler: { _, _ in true }) else { continue }
            for case let url as URL in walker {
                if isCancelled() { return nil }
                var info = stat()
                guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
                let executable = info.st_mode & (S_IXUSR | S_IXGRP | S_IXOTH) != 0
                guard isCandidate(name: url.lastPathComponent, size: Int64(info.st_size),
                                  isExecutable: executable) else { continue }
                guard seen.insert(FileIdentity(device: Int64(info.st_dev), inode: UInt64(info.st_ino))).inserted
                else { continue }
                checked += 1
                if checked % 64 == 0 { progress(checked) }
                guard startsWithMachOMagic(url) else { continue }
                // Read, not mapped: a mapped file that another app truncates mid-scan (an update)
                // would take the whole app down with SIGBUS.
                guard let data = try? Data(contentsOf: url) else { continue }
                let kinds = classify(data)
                if !kinds.isEmpty { findings.append(Finding(file: url, kinds: kinds, root: root)) }
            }
        }
        progress(checked)
        return Result(apps: group(findings), checkedFiles: checked)
    }

    private struct FileIdentity: Hashable {
        let device: Int64
        let inode: UInt64
    }

    private static func startsWithMachOMagic(_ url: URL) -> Bool {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var header = [UInt8](repeating: 0, count: 4)
        let count = header.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, 4) }
        guard count == 4 else { return false }
        return header.withUnsafeBytes { MachOSymbolTable.hasMachOMagic($0) }
    }
}
