// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// The scanner for Intel-only code in other apps: the Mach-O symbol reader,
/// what counts as a finding, the x86_64 slice of a universal file, grouping
/// by app, the fixes offered and the strings. Fixtures are built in memory.
enum IntelOnlyCodeTests {
    static func run(_ suite: TestSuite) {
        thinImages(suite)
        universalImages(suite)
        malformedFiles(suite)
        candidates(suite)
        grouping(suite)
        fixes(suite)
        walk(suite)
        translations(suite)
    }

    // MARK: - Fixtures

    private static let x86_64: UInt32 = 0x0100_0007
    private static let arm64: UInt32 = 0x0100_000C

    private struct FixtureSymbol {
        let name: String
        let defined: Bool
    }

    private static func le32(_ value: UInt32) -> [UInt8] { withUnsafeBytes(of: value.littleEndian) { Array($0) } }
    private static func le64(_ value: UInt64) -> [UInt8] { withUnsafeBytes(of: value.littleEndian) { Array($0) } }
    private static func be32(_ value: UInt32) -> [UInt8] { withUnsafeBytes(of: value.bigEndian) { Array($0) } }
    private static func be64(_ value: UInt64) -> [UInt8] { withUnsafeBytes(of: value.bigEndian) { Array($0) } }

    /// A thin 64-bit Mach-O: header, one LC_SYMTAB, nlist_64 entries, the
    /// string table and `code` as the rest of the image.
    private static func thin(cpu: UInt32, symbols: [FixtureSymbol], code: [UInt8] = []) -> [UInt8] {
        var strings: [UInt8] = [0]
        var entries: [UInt8] = []
        for symbol in symbols {
            let strx = UInt32(strings.count)
            strings += Array(symbol.name.utf8) + [0]
            entries += le32(strx)
            entries += [symbol.defined ? 0x0F : 0x01]          // N_SECT|N_EXT or N_UNDF|N_EXT
            entries += [symbol.defined ? 1 : 0]
            entries += [0, 0]
            entries += le64(symbol.defined ? 0x1000 : 0)
        }
        let headerSize = 32
        let commandSize = 24
        let symbolOffset = headerSize + commandSize
        let stringOffset = symbolOffset + entries.count
        var bytes: [UInt8] = []
        bytes += le32(0xFEED_FACF) + le32(cpu) + le32(3) + le32(6)      // magic, cpu, subtype, MH_DYLIB
        bytes += le32(1) + le32(UInt32(commandSize)) + le32(0) + le32(0) // ncmds, sizeofcmds, flags, reserved
        bytes += le32(0x2) + le32(UInt32(commandSize))                    // LC_SYMTAB
        bytes += le32(UInt32(symbolOffset)) + le32(UInt32(symbols.count))
        bytes += le32(UInt32(stringOffset)) + le32(UInt32(strings.count))
        bytes += entries + strings + code
        return bytes
    }

    /// A universal file with the given slices, each aligned to 4 KiB.
    private static func fat(_ slices: [(cpu: UInt32, bytes: [UInt8])], is64: Bool = false) -> [UInt8] {
        let entrySize = is64 ? 32 : 20
        var header = be32(is64 ? 0xCAFE_BABF : 0xCAFE_BABE) + be32(UInt32(slices.count))
        var body: [UInt8] = []
        var offset = 4096
        for slice in slices {
            header += be32(slice.cpu) + be32(0)
            if is64 {
                header += be64(UInt64(offset)) + be64(UInt64(slice.bytes.count)) + be32(12) + be32(0)
            } else {
                header += be32(UInt32(offset)) + be32(UInt32(slice.bytes.count)) + be32(12)
            }
            body += slice.bytes + [UInt8](repeating: 0, count: (4096 - slice.bytes.count % 4096) % 4096)
            offset += slice.bytes.count + (4096 - slice.bytes.count % 4096) % 4096
        }
        precondition(header.count == 8 + slices.count * entrySize)
        return header + [UInt8](repeating: 0, count: 4096 - header.count) + body
    }

    private static func classify(_ bytes: [UInt8]) -> Set<IntelOnlyCodeKind> {
        bytes.withUnsafeBytes { IntelOnlyCodeScanner.classify($0) }
    }

    private static let mklDefined = FixtureSymbol(name: "_mkl_serv_intel_cpu_true", defined: true)
    private static let mklImported = FixtureSymbol(name: "_mkl_serv_intel_cpu_true", defined: false)
    private static let fastMemsetDefined = FixtureSymbol(name: "__intel_fast_memset", defined: true)
    private static let fastMemcpyDefined = FixtureSymbol(name: "__intel_fast_memcpy", defined: true)
    /// `push rsi; call` behind padding: the dispatching entry.
    private static let dispatchCode: [UInt8] = [0xFF, 0xFF, 0xFF, 0xFF, 0x56, 0xE8, 0x6A, 0x00, 0x00, 0x00, 0x5E, 0xC3]
    /// A plain `jmp` to the generic routine, as builds without dispatch have.
    private static let jumpCode: [UInt8] = [0xE9, 0x10, 0x00, 0x00, 0x00, 0x90, 0x90, 0x90]

    // MARK: - Cases

    private static func thinImages(_ suite: TestSuite) {
        let tbb = thin(cpu: x86_64, symbols: [
            FixtureSymbol(name: "__ZN3tbb6detail2r115task_scheduler_initEv", defined: true),
            FixtureSymbol(name: "_scalable_malloc", defined: true),
            FixtureSymbol(name: "_memset", defined: false),
        ])
        suite.expect(classify(tbb).isEmpty, "a oneTBB-only library is not flagged")

        suite.expect(classify(thin(cpu: x86_64, symbols: [mklDefined])) == [.mklProcessorCheck],
                     "a library defining mkl_serv_intel_cpu_true is flagged")
        suite.expect(classify(thin(cpu: x86_64, symbols: [mklImported])).isEmpty,
                     "a library that only imports the MKL check is not flagged")
        suite.expect(classify(thin(cpu: x86_64, symbols: [
            FixtureSymbol(name: "_mkl_serv_intel_cpu_true_extra", defined: true),
            FixtureSymbol(name: "_mkl_serv_cpu_detect", defined: true),
        ])).isEmpty, "other MKL service symbols are not the processor check")

        suite.expect(classify(thin(cpu: x86_64, symbols: [fastMemsetDefined], code: dispatchCode)) == [.intelFastMemory],
                     "a dispatching __intel_fast_memset is flagged")
        suite.expect(classify(thin(cpu: x86_64, symbols: [fastMemcpyDefined], code: dispatchCode)) == [.intelFastMemory],
                     "a dispatching __intel_fast_memcpy is flagged")
        suite.expect(classify(thin(cpu: x86_64, symbols: [fastMemsetDefined], code: jumpCode)).isEmpty,
                     "an __intel_fast_memset that only jumps to the generic routine is not flagged")
        suite.expect(classify(thin(cpu: x86_64, symbols: [FixtureSymbol(name: "__intel_fast_memset", defined: false)],
                                   code: dispatchCode)).isEmpty,
                     "an imported __intel_fast_memset is not flagged")
        suite.expect(classify(thin(cpu: x86_64, symbols: [mklDefined, fastMemsetDefined], code: dispatchCode))
                         == [.mklProcessorCheck, .intelFastMemory],
                     "both kinds in one file are both reported")

        suite.expect(classify(thin(cpu: arm64, symbols: [mklDefined])).isEmpty,
                     "an arm64-only file has no x86_64 image to flag")

        let symbols = thin(cpu: x86_64, symbols: [mklDefined, mklImported]).withUnsafeBytes {
            MachOSymbolTable.x86_64Symbols(in: $0) { _ in true }
        }
        suite.expect(symbols == [MachOSymbolTable.Symbol(name: "_mkl_serv_intel_cpu_true", isDefined: true),
                                 MachOSymbolTable.Symbol(name: "_mkl_serv_intel_cpu_true", isDefined: false)],
                     "the reader tells definitions from imports")
    }

    private static func universalImages(_ suite: TestSuite) {
        let armWithMKL = thin(cpu: arm64, symbols: [mklDefined])
        let x86Clean = thin(cpu: x86_64, symbols: [FixtureSymbol(name: "_scalable_malloc", defined: true)])
        let x86WithMKL = thin(cpu: x86_64, symbols: [mklDefined])
        let armClean = thin(cpu: arm64, symbols: [FixtureSymbol(name: "_scalable_malloc", defined: true)])

        suite.expect(classify(fat([(arm64, armClean), (x86_64, x86WithMKL)])) == [.mklProcessorCheck],
                     "a universal file is judged by its x86_64 slice, even when it comes second")
        suite.expect(classify(fat([(arm64, armWithMKL), (x86_64, x86Clean)])).isEmpty,
                     "the symbol in the arm64 slice alone does not flag the file")
        suite.expect(classify(fat([(x86_64, x86WithMKL), (arm64, armClean)], is64: true)) == [.mklProcessorCheck],
                     "64-bit universal headers are read too")
        suite.expect(classify(fat([(arm64, armWithMKL)])).isEmpty, "a universal file without x86_64 is not flagged")

        let file = fat([(arm64, armClean), (x86_64, x86WithMKL)])
        let range = file.withUnsafeBytes { MachOSymbolTable.x86_64Image(in: $0) }
        suite.expect(range?.lowerBound == 8192 && range?.count == x86WithMKL.count,
                     "the x86_64 image range is the second slice")
    }

    private static func malformedFiles(_ suite: TestSuite) {
        let good = thin(cpu: x86_64, symbols: [mklDefined])
        var truncated = good
        truncated.removeLast(10)
        suite.expect(classify(truncated).isEmpty, "a truncated string table is rejected, not read past the end")
        suite.expect(classify(Array(good.prefix(40))).isEmpty, "a file cut inside its load commands is rejected")

        var hugeCount = good
        hugeCount.replaceSubrange(44..<48, with: le32(0xFFFF_FFFF))
        suite.expect(classify(hugeCount).isEmpty, "an impossible symbol count is rejected")

        var badSlice = fat([(x86_64, good)])
        badSlice.replaceSubrange(16..<20, with: be32(0x7FFF_FFFF))   // slice offset past the end
        suite.expect(classify(badSlice).isEmpty, "a slice that does not fit the file is rejected")

        // A Java class file starts with the universal magic; its version reads as a huge slice count.
        let javaClass = be32(0xCAFE_BABE) + [0x00, 0x00, 0x00, 0x34] + [UInt8](repeating: 0, count: 64)
        suite.expect(classify(javaClass).isEmpty, "a Java class file is not taken for a universal binary")
        suite.expect(classify([]).isEmpty && classify([0xCF, 0xFA]).isEmpty, "tiny buffers are rejected")

        let magic = [UInt8](good.prefix(4))
        suite.expect(magic.withUnsafeBytes { MachOSymbolTable.hasMachOMagic($0) }, "the thin magic is recognized")
        suite.expect(be32(0xCAFE_BABF).withUnsafeBytes { MachOSymbolTable.hasMachOMagic($0) },
                     "the 64-bit universal magic is recognized")
        suite.expect(!Array("#!/b".utf8).withUnsafeBytes { MachOSymbolTable.hasMachOMagic($0) },
                     "a script is not Mach-O")
    }

    private static func candidates(_ suite: TestSuite) {
        let size: Int64 = 64 * 1024
        suite.expect(IntelOnlyCodeScanner.isCandidate(name: "libmkl_core.2.dylib", size: size, isExecutable: false),
                     "a dylib is a candidate")
        suite.expect(IntelOnlyCodeScanner.isCandidate(name: "discord_krisp.node", size: size, isExecutable: false),
                     "a Node native module is a candidate")
        suite.expect(IntelOnlyCodeScanner.isCandidate(name: "MATLAB", size: size, isExecutable: true),
                     "an executable is a candidate")
        suite.expect(!IntelOnlyCodeScanner.isCandidate(name: "Assets.car", size: size, isExecutable: false),
                     "a resource file is not a candidate")
        suite.expect(!IntelOnlyCodeScanner.isCandidate(name: "tiny.dylib", size: 512, isExecutable: false),
                     "a file below the size floor is skipped")
        suite.expect(!IntelOnlyCodeScanner.isCandidate(name: "huge.dylib", size: 3 * 1024 * 1024 * 1024,
                                                      isExecutable: true),
                     "a file above the size ceiling is skipped")

        let roots = IntelOnlyCodeScanner.defaultRoots(home: URL(fileURLWithPath: "/Users/someone"))
        let paths = roots.map(\.url.path)
        suite.expect(paths.contains("/Applications") && paths.contains("/Users/someone/Applications")
                         && paths.contains("/Library/Audio/Plug-Ins")
                         && paths.contains("/Users/someone/Library/Audio/Plug-Ins"),
                     "apps and audio plug-ins are scanned")
        suite.expect(roots.first { $0.url.lastPathComponent == "discord" }?.ownerName == "Discord",
                     "Discord's module folder is scanned and named")
    }

    private static func grouping(_ suite: TestSuite) {
        let apps = IntelOnlyCodeScanner.Root(URL(fileURLWithPath: "/Applications"))
        let discord = IntelOnlyCodeScanner.Root(URL(fileURLWithPath: "/Users/someone/Library/Application Support/discord"),
                                                ownerName: "Discord")
        let plugins = IntelOnlyCodeScanner.Root(URL(fileURLWithPath: "/Library/Audio/Plug-Ins"))
        func finding(_ path: String, _ kinds: Set<IntelOnlyCodeKind>, _ root: IntelOnlyCodeScanner.Root)
            -> IntelOnlyCodeScanner.Finding {
            IntelOnlyCodeScanner.Finding(file: URL(fileURLWithPath: path), kinds: kinds, root: root)
        }
        let grouped = IntelOnlyCodeScanner.group([
            finding("/Applications/MATLAB_R2023a.app/bin/maci64/mkl.dylib", [.mklProcessorCheck], apps),
            finding("/Applications/MATLAB_R2023a.app/sys/os/maci64/libiomp5.dylib", [.intelFastMemory], apps),
            finding("/Users/someone/Library/Application Support/discord/app-0.0.425/modules/discord_krisp-1/discord_krisp/discord_krisp.node",
                    [.mklProcessorCheck], discord),
            finding("/Users/someone/Library/Application Support/discord/app-0.0.426/modules/discord_krisp-1/discord_krisp/discord_krisp.node",
                    [.mklProcessorCheck], discord),
            finding("/Applications/Adobe Photoshop 2024/Adobe Photoshop 2024.app/Contents/Frameworks/MMXCore.framework/Versions/A/MMXCore",
                    [.intelFastMemory], apps),
            finding("/Library/Audio/Plug-Ins/Components/WaveShell1-AU 14.12.component/Contents/MacOS/WaveShell1-AU 14.12",
                    [.mklProcessorCheck], plugins),
        ])
        suite.expect(grouped.map(\.name) == ["Adobe Photoshop 2024", "Discord", "MATLAB_R2023a", "WaveShell1-AU 14.12"],
                     "findings are grouped by app, plug-in or named folder, sorted by name: \(grouped.map(\.name))")
        let matlab = grouped.first { $0.name == "MATLAB_R2023a" }
        suite.expect(matlab?.kinds == [.mklProcessorCheck, .intelFastMemory] && matlab?.files.count == 2,
                     "an app's kinds and files are merged")
        suite.expect(matlab?.relativeFilePaths == ["bin/maci64/mkl.dylib", "sys/os/maci64/libiomp5.dylib"],
                     "file paths are shown relative to the app")
        suite.expect(matlab?.revealTargets == [URL(fileURLWithPath: "/Applications/MATLAB_R2023a.app")],
                     "Reveal in Finder selects the app bundle")
        let discordApp = grouped.first { $0.name == "Discord" }
        suite.expect(discordApp?.files.count == 2 && discordApp?.revealTargets == discordApp?.files,
                     "every Discord version folder lands in one entry, and Reveal selects the modules")
        suite.expect(grouped.first { $0.name == "Adobe Photoshop 2024" }?.url.path
                         == "/Applications/Adobe Photoshop 2024/Adobe Photoshop 2024.app",
                     "an app inside a plain folder is the owner, not the folder")

        let nested = IntelOnlyCodeScanner.owner(
            of: URL(fileURLWithPath: "/Applications/Big.app/Contents/Helpers/Helper.app/Contents/MacOS/Helper"), in: apps)
        suite.expect(nested.name == "Big", "a helper app inside an app reports the outer app")
    }

    private static func fixes(_ suite: TestSuite) {
        typealias Scanner = IntelOnlyCodeScanner
        suite.expect(Scanner.fixes(for: [.mklProcessorCheck], fixupLoaded: false) == [.intelMKLFixup, .friendlyAMD],
                     "the MKL check gets IntelMKLFixup first, then FriendlyAMD")
        suite.expect(Scanner.fixes(for: [.mklProcessorCheck], fixupLoaded: true) == [.fixupLoaded],
                     "with IntelMKLFixup loaded, the MKL check is reported as handled")
        suite.expect(Scanner.fixes(for: [.intelFastMemory], fixupLoaded: true) == [.fastMemoryNote, .friendlyAMD],
                     "the memory routines get FriendlyAMD even with IntelMKLFixup loaded")
        suite.expect(Scanner.fixes(for: [.mklProcessorCheck, .intelFastMemory], fixupLoaded: false)
                         == [.intelMKLFixup, .fastMemoryNote, .friendlyAMD],
                     "both kinds list FriendlyAMD once")
        suite.expect(Scanner.fixes(for: [], fixupLoaded: false).isEmpty, "nothing found, nothing offered")
        suite.expect(IntelOnlyCodeScan.fixupBundleID == "com.github.whatdahopper.IntelMKLFixup",
                     "the loaded-kext check looks for IntelMKLFixup's bundle identifier")
    }

    /// The walk on a temporary folder: a symbolic link loop is not followed,
    /// a hard link is read once, and a non-candidate is never opened.
    private static func walk(_ suite: TestSuite) {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("intel-only-code-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: root) }
        do {
            let lib = root.appendingPathComponent("Tool.app/Contents/Frameworks", isDirectory: true)
            try manager.createDirectory(at: lib, withIntermediateDirectories: true)
            let padding = [UInt8](repeating: 0, count: 8192)
            let mkl = lib.appendingPathComponent("libmkl_core.dylib")
            try Data(thin(cpu: x86_64, symbols: [mklDefined]) + padding).write(to: mkl)
            try Data(thin(cpu: x86_64, symbols: [FixtureSymbol(name: "_scalable_malloc", defined: true)]) + padding)
                .write(to: lib.appendingPathComponent("libtbb.12.dylib"))
            try Data(thin(cpu: x86_64, symbols: [mklDefined]) + padding)
                .write(to: lib.appendingPathComponent("notes.txt"))
            try manager.linkItem(at: mkl, to: lib.appendingPathComponent("libmkl_core.2.dylib"))
            try manager.createSymbolicLink(at: lib.appendingPathComponent("loop"), withDestinationURL: root)

            let result = IntelOnlyCodeScanner.scan(roots: [IntelOnlyCodeScanner.Root(root)])
            suite.expect(result?.apps.count == 1 && result?.apps.first?.name == "Tool",
                         "the walk finds the app with MKL: \(String(describing: result?.apps.map(\.name)))")
            suite.expect(result?.apps.first?.files.count == 1, "a hard-linked copy is read once")
            suite.expect(result?.checkedFiles == 2, "only the two dylibs are checked: \(result?.checkedFiles ?? -1)")

            var calls = 0
            let cancelled = IntelOnlyCodeScanner.scan(roots: [IntelOnlyCodeScanner.Root(root)],
                                                      isCancelled: { calls += 1; return calls > 1 })
            suite.expect(cancelled == nil, "a cancelled walk returns no result")

            let missing = IntelOnlyCodeScanner.scan(roots: [IntelOnlyCodeScanner.Root(root.appendingPathComponent("none"))])
            suite.expect(missing?.apps.isEmpty == true && missing?.checkedFiles == 0, "a missing root is skipped")
        } catch {
            suite.expect(false, "the walk fixture could be written: \(error)")
        }
    }

    private static func translations(_ suite: TestSuite) {
        for language in AppLanguage.allCases {
            let s = FeatureStrings.intelOnlyCode(language)
            let fields = [s.title, s.explanation, s.scanButton, s.cancelButton, s.checkedFormat, s.scanHint,
                          s.emptyState, s.revealInFinder, s.kindMKL, s.kindFastMemory, s.fixHeader,
                          s.fixupLoaded, s.fixupDescription, s.friendlyAMDDescription, s.fastMemoryNote]
            suite.expect(fields.allSatisfy { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                             && Set(fields).count == fields.count,
                         "\(language): the Intel-only code strings are filled and distinct")
            suite.expect(s.checkedFormat.components(separatedBy: "%d").count == 2
                             && !String(format: s.checkedFormat, 42).contains("%"),
                         "\(language): the checked-files label takes exactly one number")
            suite.expect(s.fixupLoaded.contains("IntelMKLFixup") && s.fastMemoryNote.contains("FriendlyAMD"),
                         "\(language): product names stay untranslated")
        }
    }
}
